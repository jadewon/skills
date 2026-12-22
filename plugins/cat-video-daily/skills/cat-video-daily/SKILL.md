---
name: cat-video-daily
description: 매일 오후 Mastodon 고양이 해시태그에서 좋아요가 가장 많은 영상(10초 이상, 고양이가 주인공인지 Haiku 가 판정)을 골라 Slack 채널에 업로드한다. 결정론 스크립트라 그대로 실행만 한다.
allowed-tools: Bash
---

# Cat Video Daily

선택·다운로드·업로드는 결정론 스크립트가 하고, 스크립트 안에서 `claude -p --model haiku` 는 두 가지만 한다: 후보 영상의 주인공이 고양이인지 판정(아래 "주인공 판정"), 글 내용을 한국어 한 줄 제목으로 바꾸기(실패하거나, CLI 가 오류·사용량 한도 응답을 내거나, 답이 한 줄짜리 `TITLE: <제목>` 이 아니면 제목 없이 게시 — 설명 문장이나 "제목:" 머리말이 제목에 섞이지 않게). 보통은 cron 에서 `cat-video-daily.sh` 를 직접 실행한다. 이 스킬은 수동 실행용이다.

## 절대 규칙

- 코드베이스 탐색/구조 파악을 하지 마라. 아래 실행만 하면 끝이다.
- 메시지를 직접 작성하거나 가공하지 마라.

## 실행

```bash
"${CLAUDE_SKILL_DIR}/cat-video-daily.sh"
```

공휴일 체크 → Mastodon 해시태그(catsofmastodon, caturday, cats) 최근 7일 영상 수집 → 좋아요 순 정렬(이미 올린 글·CW 글·API 길이 10초 미만 영상 제외) → 주인공 판정 → 내려받기 → 길이 확인 → Haiku 한국어 제목 → Slack 업로드까지 스크립트가 처리한다. `ok` 또는 `공휴일 스킵` 이면 정상, 비-0 종료면 stderr 에러를 보고한다. `--dry-run` 은 전송 없이 고르고 주인공 판정·내려받기·길이 확인까지만 한다.

주인공 판정: 해시태그만으로 모으면 고양이가 구석에 잠깐 나오는 다른 영상도 들어온다(2026-12-21 dog-video-daily 가 사슴 떼가 강을 건너는 영상을 올렸고, 고르는 방식이 같다). 그래서 내려받기 전에 후보마다 Haiku 에게 글 본문·해시태그·영상 대체텍스트(alt)를 주고 고양이가 영상의 주인공인지 묻는다. 해시태그만으로는 통과하지 않는다. 화면은 보지 않는다(buddies 에 ffmpeg 없음). When it fires: 답이 한 줄짜리 `YES: <이유>` 가 아니거나(`NO: …`, 그 밖의 문장), 호출이 실패하거나, 해시태그를 뺀 본문과 alt 가 둘 다 비어 있으면 그 후보를 건너뛰고(stderr `skip: <링크> | not mainly a cat: <이유>`) 다음 후보를 시도한다. 상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 — Haiku 가 그 시각에 계속 실패하면 그날은 영상이 올라가지 않는다.

길이 확인: 내려받은 파일의 MP4 헤더에서 실제 길이를 재서(python3, ffprobe 불필요) 10초 미만, API 길이의 90% 미만, 파일이 중간에서 끊김, 길이를 읽을 수 없음 중 하나면 올리지 않는다. 걸리면 그 후보를 건너뛰고(stderr `skip:` 줄에 이유) 다음으로 좋아요가 많은 후보를 시도하며, 상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 으로 끝난다. 내려받기가 실패하거나(`skip: <링크> | download failed`) 받은 파일이 영상이 아니어도(`skip: <링크> | not a video (<mime>)`) 같은 식으로 다음 후보로 넘어간다.

## 파일만 받기 (`--file-only`)

```bash
"${CLAUDE_SKILL_DIR}/cat-video-daily.sh" --file-only --out-dir <dir> [--model <id>]
```

요청 때 한 편을 Slack 에 올리지 않고 파일로만 받는다. `.env`·`SLACK_*` 를 읽지 않고, 공휴일 확인과 Slack 호출을 하지 않는다. 후보 검색·주인공 판정·길이 확인·제목은 매일 실행과 같다. 고른 영상을 `<dir>` 에 복사하고, stdout 마지막에 게시했을 메시지 줄과 `file: <절대 경로>` 를 출력한 뒤 exit 0. 후보가 없으면 매일 실행과 같은 `ERROR:` 줄과 exit 3. 중복 방지: `posted.txt`(채널에 올린 것)와 같은 폴더의 `file-only-posted.txt`(이 모드로 받은 것)를 둘 다 빼고 고르며, 복사에 성공한 글만 `file-only-posted.txt` 에 쌓는다. 매일 실행은 `posted.txt` 만 본다. `--model <id>` 는 주인공 판정·제목용 `claude -p` 의 모델이다(기본 `haiku`, cron 은 기본값으로 돈다). Git Bash(Windows)에서도 돈다: `CLAUDE_BIN` 이 없으면 `CLAUDE_BIN.exe` 를 쓰고, 네이티브 `jq.exe`·`python.exe` 출력의 CRLF 는 지운다.

## 셋업

- Slack 설정은 `~/.config/cat-daily/.env` (cat-photo-daily 와 공유, `SLACK_BOT_TOKEN` / `SLACK_CHANNEL`). 봇 토큰에 `files:write` 필요. `claude` 경로는 `CLAUDE_BIN` (기본 `~/.local/bin/claude`).
- 게시 기록: `~/.local/state/cat-video-daily/posted.txt` — 같은 영상을 다시 올리지 않는다.
- cron 예시: `0 16 * * 1-5 <repo>/plugins/cat-video-daily/skills/cat-video-daily/cat-video-daily.sh > /tmp/cat-video-daily.log 2>&1`
