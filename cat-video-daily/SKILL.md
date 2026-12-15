---
name: cat-video-daily
description: 매일 오후 Mastodon 고양이 해시태그에서 좋아요가 가장 많은 영상을 골라 Slack 채널에 업로드한다. 결정론 스크립트라 그대로 실행만 한다.
allowed-tools: Bash
---

# Cat Video Daily

선택·다운로드·업로드는 결정론 스크립트가 하고, 글 내용을 한국어 한 줄 제목으로 바꾸는 것만 스크립트 안에서 `claude -p --model haiku` 로 한다(실패하거나 CLI 가 오류·사용량 한도 응답을 내면 제목 없이 게시). 보통은 cron 에서 `cat-video-daily.sh` 를 직접 실행한다. 이 스킬은 수동 실행용이다.

## 절대 규칙

- 코드베이스 탐색/구조 파악을 하지 마라. 아래 실행만 하면 끝이다.
- 메시지를 직접 작성하거나 가공하지 마라.

## 실행

```bash
"${CLAUDE_SKILL_DIR}/cat-video-daily.sh"
```

공휴일 체크 → Mastodon 해시태그(catsofmastodon, caturday, cats) 최근 7일 영상 수집 → 좋아요 순 정렬(이미 올린 글·CW 글·API 길이 10초 미만 영상 제외) → 내려받기 → 길이 확인 → Haiku 한국어 제목 → Slack 업로드까지 스크립트가 처리한다. `ok` 또는 `공휴일 스킵` 이면 정상, 비-0 종료면 stderr 에러를 보고한다. `--dry-run` 은 전송 없이 고르고 내려받기·길이 확인까지만 한다.

길이 확인: 내려받은 파일의 MP4 헤더에서 실제 길이를 재서(python3, ffprobe 불필요) 10초 미만, API 길이의 90% 미만, 파일이 중간에서 끊김, 길이를 읽을 수 없음 중 하나면 올리지 않는다. 걸리면 그 후보를 건너뛰고(stderr `skip:` 줄에 이유) 다음으로 좋아요가 많은 후보를 시도하며, 상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 으로 끝난다.

## 셋업

- Slack 설정은 `~/.config/cat-daily/.env` (cat-photo-daily 와 공유, `SLACK_BOT_TOKEN` / `SLACK_CHANNEL`). 봇 토큰에 `files:write` 필요. `claude` 경로는 `CLAUDE_BIN` (기본 `~/.local/bin/claude`).
- 게시 기록: `~/.local/state/cat-video-daily/posted.txt` — 같은 영상을 다시 올리지 않는다.
- cron 예시: `0 16 * * 1-5 <repo>/plugins/cat-video-daily/skills/cat-video-daily/cat-video-daily.sh > /tmp/cat-video-daily.log 2>&1`
