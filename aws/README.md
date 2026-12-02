# MeTube AWS 배포

비공개 S3 버킷에 저장된 MP4 파일을 CloudFront를 통해 조회하고 재생하는 정적 웹 사이트입니다. 영상 콘텐츠를 제외한 화면은 검정과 흰색만 사용합니다.

## 구성

```text
브라우저 ── HTTPS ──> CloudFront
                      ├─ 기본 경로 ── OAC ──> 비공개 SiteBucket
                      └─ /videos/* ─ OAC ──> 비공개 VideoBucket

브라우저 ──> Lambda Function URL ──> Python Lambda
                                      └─ ListObjectsV2 ──> VideoBucket
```

- 두 S3 버킷의 Public Access Block 네 항목을 모두 활성화합니다.
- 버킷 정책은 해당 CloudFront 배포의 서비스 주체와 배포 ARN만 읽도록 허용합니다.
- 브라우저는 사이트와 영상을 같은 CloudFront 출처에서 요청합니다.
- Lambda 실행 역할은 `videos/` 접두사의 목록 조회만 허용합니다.
- Lambda Function URL의 브라우저 CORS 출처는 CloudFront 사이트 주소로 제한합니다.

S3 버킷 자체는 요청 주체가 될 수 없으므로 SiteBucket이 VideoBucket을 직접 읽지는 않습니다. 대신 동일 CloudFront 배포의 OAC만 두 버킷에 접근합니다. S3 REST URL을 통한 익명 직접 접근은 거부됩니다.

## 화면 동작

- 처음에는 `.mp4` 확장자를 제거한 비디오 제목만 표시합니다.
- 제목을 선택하면 해당 비디오가 표시되고, 다시 선택하면 숨겨집니다.
- 영상 소스는 제목을 처음 펼칠 때 로드합니다.
- 상단 검색 입력은 확장자를 제거한 제목을 기준으로 즉시 필터링합니다.
- 페이지를 새로 고치면 Lambda가 현재 S3 목록을 다시 조회합니다.
- 각 영상 URL에는 ETag가 포함되므로 같은 키의 파일을 수정해도 이전 CloudFront 캐시와 구분됩니다.

## 파일

- `template.yaml`: S3, CloudFront OAC와 배포, Lambda, IAM을 정의한 SAM 템플릿
- `site/`: 정적 웹 사이트
- `../videos/`: AWS와 Docker가 함께 사용하는 로컬 MP4 원본
- `scripts/deploy.sh`: 스택 배포, 파일 업로드, CloudFront 무효화
- `scripts/verify.sh`: 비공개 S3, HTTPS 사이트, Range GET, 목록 변경 검증

## 배포

Git Bash에서 `aws/` 디렉터리로 이동해 실행합니다. 스크립트는 기본적으로 `../.aws/credentials.sh`를 불러오고 임시 자격 증명의 네 변수를 확인합니다.

```bash
cd aws
bash scripts/deploy.sh
bash scripts/verify.sh
```

다른 스택 이름을 사용하려면 다음과 같이 실행합니다.

```bash
STACK_NAME=metube bash scripts/deploy.sh
STACK_NAME=metube bash scripts/verify.sh
```

CloudFormation이 `AWS::Serverless-2016-10-31` 변환을 서버 측에서 처리하므로 SAM CLI가 없는 환경에서도 배포할 수 있습니다.

## 배포 후 비디오 관리

비디오 버킷 이름은 스택 출력에서 확인합니다.

```bash
aws cloudformation describe-stacks \
  --stack-name metube \
  --query "Stacks[0].Outputs[?OutputKey=='VideoBucketName'].OutputValue" \
  --output text
```

추가 또는 수정:

```bash
aws s3 cp sample.mp4 "s3://<VIDEO_BUCKET>/videos/sample.mp4" \
  --content-type video/mp4
```

삭제:

```bash
aws s3 rm "s3://<VIDEO_BUCKET>/videos/sample.mp4"
```

변경 후 페이지를 새로 고치면 목록에 반영됩니다. `.mp4` 확장자 비교는 대소문자를 구분하지 않으며 하위 디렉터리도 목록에 포함됩니다.

## 접근 범위

S3 원본은 비공개이지만 CloudFront 사이트와 영상 경로는 인증 없이 공개됩니다. 공개 사이트의 브라우저가 영상을 재생하려면 CloudFront 뷰어 접근은 허용되어야 합니다. 사용자별 접근 제어가 필요하면 CloudFront 서명 URL 또는 서명 쿠키와 인증 계층을 추가해야 합니다.

두 버킷에는 `DeletionPolicy: Retain`을 적용했습니다. 스택을 삭제해도 버킷과 데이터는 유지되며 S3와 CloudFront 사용 요금이 발생합니다.
