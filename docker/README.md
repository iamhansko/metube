# 로컬 Docker 실행

AWS를 사용하지 않을 때의 독립 실행 구성입니다. 이 디렉터리 안의 소스만 Docker 이미지에 포함되며, AWS용 사이트와 SAM 템플릿은 `../aws/`에 분리되어 있습니다.

## 구성

```text
브라우저 :8080
  └─ Python/Gunicorn 웹 컨테이너
       ├─ 정적 사이트
       ├─ GET /api/videos: RustFS 객체 목록
       └─ GET /videos/*: RustFS Range 스트리밍

웹 컨테이너 ── 비공개 Compose 네트워크 ── RustFS :9000
초기화 컨테이너 ── videos/*.mp4 멀티파트 업로드 ── RustFS
```

RustFS 버킷에는 공개 정책을 설정하지 않습니다. 브라우저는 RustFS 객체 URL을 직접 사용하지 않고 웹 컨테이너의 같은 출처를 통해 영상을 재생합니다.

RustFS 이미지, 포트, 환경 변수와 `/health` 사용법은 [RustFS 공식 Docker 설치 문서](https://docs.rustfs.com/en/installation/container/docker)를 기준으로 구성했습니다. 문서 내용은 라이선스 준수를 위해 요약해 기술했습니다.

## 파일

- `Dockerfile`: 웹 서버와 초기 적재 작업이 공유하는 Python 이미지
- `docker-compose.yaml`: RustFS, 초기화 작업, 웹 사이트 서비스
- `app.py`: 목록 API, 정적 파일 제공, MP4 Range 프록시
- `seed.py`: `../videos/`의 MP4를 RustFS에 멀티파트 업로드
- `site/`: Docker 전용 UI 복사본
- `.env.example`: 로컬 포트와 자격 증명 예시

## 실행

```bash
cd docker
cp .env.example .env
```

`.env`의 `RUSTFS_ACCESS_KEY`와 `RUSTFS_SECRET_KEY`를 고유한 임의 값으로 바꾼 후 실행합니다.

```bash
docker compose up --build -d
docker compose logs -f rustfs-init
```

초기 적재 작업이 완료되면 다음 주소를 사용합니다.

- 웹 사이트: http://localhost:8080
- RustFS S3 API: http://localhost:9000
- RustFS Console: http://localhost:9001

상태 확인:

```bash
docker compose ps
curl --fail http://localhost:8080/health
curl --fail http://localhost:9000/health
```

## 영상 변경 반영

`videos/`에 MP4를 추가하거나 수정한 후 초기화 작업을 다시 실행합니다.

```bash
docker compose run --rm rustfs-init
```

파일 크기와 수정 시간이 같은 객체는 건너뜁니다. 초기화 작업은 RustFS에만 존재하는 객체를 자동 삭제하지 않습니다. RustFS Console이나 S3 호환 클라이언트에서 객체를 삭제하면 웹 페이지 새로 고침 시 목록에서 사라집니다.

## 종료와 데이터

컨테이너를 종료해도 `metube-rustfs-data` 볼륨은 유지됩니다.

```bash
docker compose down
```

다음 명령은 업로드된 영상까지 영구 삭제하므로 필요한 경우에만 실행합니다.

```bash
docker compose down --volumes
```
