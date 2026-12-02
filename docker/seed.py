import os
import threading
import time
from pathlib import Path

import boto3
from boto3.s3.transfer import S3Transfer, TransferConfig
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

S3_ENDPOINT_URL = os.environ["S3_ENDPOINT_URL"]
RUSTFS_ACCESS_KEY = os.environ["RUSTFS_ACCESS_KEY"]
RUSTFS_SECRET_KEY = os.environ["RUSTFS_SECRET_KEY"]
RUSTFS_BUCKET = os.getenv("RUSTFS_BUCKET", "metube")
S3_REGION = os.getenv("S3_REGION", "us-east-1")
VIDEO_PREFIX = os.getenv("VIDEO_PREFIX", "videos/").strip("/") + "/"
SEED_DIRECTORY = Path(os.getenv("SEED_DIRECTORY", "/seed-videos"))
MULTIPART_CHUNK_SIZE = 64 * 1024 * 1024

S3 = boto3.client(
    "s3",
    endpoint_url=S3_ENDPOINT_URL,
    aws_access_key_id=RUSTFS_ACCESS_KEY,
    aws_secret_access_key=RUSTFS_SECRET_KEY,
    region_name=S3_REGION,
    config=Config(
        signature_version="s3v4",
        s3={"addressing_style": "path"},
        retries={"max_attempts": 8, "mode": "standard"},
    ),
)


class UploadProgress:
    def __init__(self, name, total):
        self.name = name
        self.total = total
        self.transferred = 0
        self.next_report = 0.1
        self.lock = threading.Lock()

    def __call__(self, amount):
        with self.lock:
            self.transferred += amount
            ratio = self.transferred / self.total
            if ratio >= self.next_report or self.transferred >= self.total:
                print(f"Uploading {self.name}: {ratio:.0%}", flush=True)
                self.next_report += 0.1


def wait_for_rustfs():
    for attempt in range(1, 61):
        try:
            S3.list_buckets()
            return
        except (BotoCoreError, ClientError):
            if attempt == 60:
                raise
            time.sleep(2)


def ensure_bucket():
    try:
        S3.head_bucket(Bucket=RUSTFS_BUCKET)
        print(f"Bucket already exists: {RUSTFS_BUCKET}", flush=True)
        return
    except ClientError as error:
        status = error.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
        if status not in {403, 404}:
            raise

    try:
        S3.create_bucket(Bucket=RUSTFS_BUCKET)
        print(f"Created bucket: {RUSTFS_BUCKET}", flush=True)
    except ClientError as error:
        code = error.response.get("Error", {}).get("Code")
        if code not in {"BucketAlreadyExists", "BucketAlreadyOwnedByYou"}:
            raise


def source_metadata(path):
    stat = path.stat()
    return {
        "source-size": str(stat.st_size),
        "source-mtime-ns": str(stat.st_mtime_ns),
    }


def object_is_current(key, path, metadata):
    try:
        current = S3.head_object(Bucket=RUSTFS_BUCKET, Key=key)
    except ClientError as error:
        status = error.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
        if status == 404:
            return False
        raise

    return (
        current.get("ContentLength") == path.stat().st_size
        and current.get("Metadata", {}).get("source-size") == metadata["source-size"]
        and current.get("Metadata", {}).get("source-mtime-ns") == metadata["source-mtime-ns"]
    )


def upload_videos():
    if not SEED_DIRECTORY.is_dir():
        raise RuntimeError(f"Seed directory does not exist: {SEED_DIRECTORY}")

    paths = sorted(
        path for path in SEED_DIRECTORY.rglob("*") if path.is_file() and path.suffix.lower() == ".mp4"
    )
    if not paths:
        print("No MP4 files found; the bucket remains empty.", flush=True)
        return

    transfer = S3Transfer(
        S3,
        config=TransferConfig(
            multipart_threshold=MULTIPART_CHUNK_SIZE,
            multipart_chunksize=MULTIPART_CHUNK_SIZE,
            max_concurrency=4,
            use_threads=True,
        ),
    )

    for path in paths:
        relative = path.relative_to(SEED_DIRECTORY).as_posix()
        key = VIDEO_PREFIX + relative
        metadata = source_metadata(path)
        if object_is_current(key, path, metadata):
            print(f"Unchanged, skipping: {relative}", flush=True)
            continue

        print(f"Starting upload: {relative} ({path.stat().st_size} bytes)", flush=True)
        transfer.upload_file(
            str(path),
            RUSTFS_BUCKET,
            key,
            callback=UploadProgress(relative, path.stat().st_size),
            extra_args={
                "CacheControl": "no-store, max-age=0",
                "ContentType": "video/mp4",
                "Metadata": metadata,
            },
        )
        print(f"Uploaded: s3://{RUSTFS_BUCKET}/{key}", flush=True)


def print_summary():
    count = 0
    total = 0
    paginator = S3.get_paginator("list_objects_v2")
    for page in paginator.paginate(Bucket=RUSTFS_BUCKET, Prefix=VIDEO_PREFIX):
        for item in page.get("Contents", []):
            if item["Key"].lower().endswith(".mp4"):
                count += 1
                total += item["Size"]
    print(f"RustFS contains {count} MP4 file(s), {total} bytes total.", flush=True)


def main():
    wait_for_rustfs()
    ensure_bucket()
    upload_videos()
    print_summary()


if __name__ == "__main__":
    main()
