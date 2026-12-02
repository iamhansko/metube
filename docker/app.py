import logging
import os
import re
from datetime import UTC
from email.utils import format_datetime
from pathlib import PurePosixPath
from urllib.parse import quote

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError
from flask import Flask, Response, abort, jsonify, request, send_from_directory, stream_with_context

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"))
LOGGER = logging.getLogger(__name__)

S3_ENDPOINT_URL = os.environ["S3_ENDPOINT_URL"]
RUSTFS_ACCESS_KEY = os.environ["RUSTFS_ACCESS_KEY"]
RUSTFS_SECRET_KEY = os.environ["RUSTFS_SECRET_KEY"]
RUSTFS_BUCKET = os.getenv("RUSTFS_BUCKET", "metube")
S3_REGION = os.getenv("S3_REGION", "us-east-1")
VIDEO_PREFIX = os.getenv("VIDEO_PREFIX", "videos/").strip("/") + "/"
STREAM_CHUNK_SIZE = 1024 * 1024
RANGE_PATTERN = re.compile(r"^bytes=(\d*)-(\d*)$")

S3 = boto3.client(
    "s3",
    endpoint_url=S3_ENDPOINT_URL,
    aws_access_key_id=RUSTFS_ACCESS_KEY,
    aws_secret_access_key=RUSTFS_SECRET_KEY,
    region_name=S3_REGION,
    config=Config(
        signature_version="s3v4",
        s3={"addressing_style": "path"},
        retries={"max_attempts": 5, "mode": "standard"},
    ),
)

app = Flask(__name__, static_folder="site", static_url_path="")
app.config["SEND_FILE_MAX_AGE_DEFAULT"] = 0


@app.after_request
def add_response_headers(response):
    response.headers.setdefault("X-Content-Type-Options", "nosniff")
    response.headers.setdefault("X-Frame-Options", "DENY")
    response.headers.setdefault("Referrer-Policy", "no-referrer")
    if request.path.startswith("/api/"):
        response.headers["Cache-Control"] = "no-store, max-age=0"
    return response


@app.get("/")
def index():
    return send_from_directory(app.static_folder, "index.html", max_age=0)


@app.get("/health")
def health():
    try:
        S3.head_bucket(Bucket=RUSTFS_BUCKET)
    except ClientError:
        LOGGER.exception("RustFS bucket health check failed")
        return jsonify({"status": "unhealthy"}), 503
    return jsonify({"status": "ok"})


@app.get("/api/videos")
def list_videos():
    videos = []
    paginator = S3.get_paginator("list_objects_v2")

    for page in paginator.paginate(Bucket=RUSTFS_BUCKET, Prefix=VIDEO_PREFIX):
        for item in page.get("Contents", []):
            key = item["Key"]
            if key == VIDEO_PREFIX or not key.lower().endswith(".mp4"):
                continue

            name = key[len(VIDEO_PREFIX) :]
            etag = item.get("ETag", "").strip('"')
            encoded_name = quote(name, safe="/-_.~")
            cache_version = quote(etag or item["LastModified"].isoformat(), safe="")
            videos.append(
                {
                    "key": key,
                    "name": name,
                    "size": item["Size"],
                    "lastModified": item["LastModified"].isoformat(),
                    "etag": etag,
                    "url": f"/videos/{encoded_name}?v={cache_version}",
                }
            )

    videos.sort(key=lambda video: video["name"].casefold())
    return jsonify({"videos": videos, "count": len(videos)})


def safe_video_key(name):
    if not name or "\\" in name:
        abort(404)

    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or not name.lower().endswith(".mp4"):
        abort(404)
    return VIDEO_PREFIX + path.as_posix()


def s3_error_status(error):
    code = error.response.get("Error", {}).get("Code", "")
    if code in {"NoSuchKey", "NotFound", "404"}:
        return 404
    if code in {"InvalidRange", "416"}:
        return 416
    LOGGER.exception("RustFS request failed")
    return 502


def video_headers(s3_response):
    headers = {
        "Accept-Ranges": "bytes",
        "Cache-Control": "no-store, max-age=0",
        "Content-Type": s3_response.get("ContentType", "video/mp4"),
    }
    if "ContentLength" in s3_response:
        headers["Content-Length"] = str(s3_response["ContentLength"])
    if "ContentRange" in s3_response:
        headers["Content-Range"] = s3_response["ContentRange"]
    if "ETag" in s3_response:
        headers["ETag"] = s3_response["ETag"]
    if "LastModified" in s3_response:
        headers["Last-Modified"] = format_datetime(
            s3_response["LastModified"].astimezone(UTC), usegmt=True
        )
    return headers


@app.route("/videos/<path:name>", methods=["GET", "HEAD"])
def stream_video(name):
    key = safe_video_key(name)

    if request.method == "HEAD":
        try:
            metadata = S3.head_object(Bucket=RUSTFS_BUCKET, Key=key)
        except ClientError as error:
            abort(s3_error_status(error))
        return Response(status=200, headers=video_headers(metadata))

    range_header = request.headers.get("Range")
    parameters = {"Bucket": RUSTFS_BUCKET, "Key": key}
    if range_header:
        match = RANGE_PATTERN.fullmatch(range_header.strip())
        if not match or (not match.group(1) and not match.group(2)):
            return Response(status=416, headers={"Accept-Ranges": "bytes"})
        parameters["Range"] = range_header.strip()

    try:
        s3_response = S3.get_object(**parameters)
    except ClientError as error:
        abort(s3_error_status(error))

    body = s3_response["Body"]

    def generate():
        try:
            while True:
                chunk = body.read(STREAM_CHUNK_SIZE)
                if not chunk:
                    break
                yield chunk
        finally:
            body.close()

    status = 206 if "ContentRange" in s3_response else 200
    return Response(
        stream_with_context(generate()),
        status=status,
        headers=video_headers(s3_response),
        direct_passthrough=True,
    )
