#!/usr/bin/env bash
# dog-video-daily.sh — Mastodon 강아지 해시태그에서 좋아요가 가장 많은 영상을 골라 Slack 에 업로드한다.
# 선택·다운로드·업로드는 결정론 스크립트가 하고, 글 내용 → 한국어 한 줄 제목만 Haiku 로 만든다.
# 그래서 스킬(claude -p /...)이 아니라 cron 에서 이 스크립트를 직접 실행한다. Haiku 가 실패하면 제목 없이 올린다.
#
# 소스: Mastodon 공개 해시태그 타임라인 (키/가입 불필요). favourites_count 가 좋아요 수다.
# 2026-11-19 조사 시 Reddit·Bluesky 는 403, Giphy 공개키는 BANNED, Pexels 는 신규 키 발급 중단이었다.
# 같은 영상을 다시 올리지 않도록 게시한 글 URI 를 상태 파일에 쌓는다.
#
# usage: dog-video-daily.sh [--dry-run]   (--dry-run: 고르고 내려받기까지만, Slack 전송 안 함)
set -euo pipefail

TAGS=(dogsofmastodon dogs puppy)
TITLE="오늘의 인기 댕댕이 영상"
LABEL="댕댕이 영상"
ANIMAL=댕댕이
NAME=dog-video-daily
ENV_FILE="${DOG_DAILY_ENV:-$HOME/.config/dog-daily/.env}"

INSTANCE="${MASTODON_INSTANCE:-https://mastodon.social}"
PAGES=5
MAX_AGE_DAYS=7
MAX_BYTES=$((100 * 1024 * 1024))
CLAUDE_BIN="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
# 한국 쇼츠 제목 스타일(2026-11-23 조사): "~하는 댕댕이/고양이", 결말·반응 강조, 입말·ㅋㅋ.
TITLE_PROMPT='너는 고양이·강아지 영상을 Slack 에 올리는 한국인이다. Mastodon 글 본문과 영상 대체텍스트(alt)를 읽고, 한국 유튜브 쇼츠처럼 자연스러운 한국어 제목 한 줄을 쓴다.

스타일
- 장면을 짧게 묘사하고, 결말이나 반응이 있으면 붙인다. "~하는 고양이", "~한 댕댕이", "~본 댕댕이 반응", "~의 결말" 같은 형태.
- 입말로 쓴다. 웃긴 장면이면 끝에 ㅋㅋ 를 붙여도 된다.
- 한국에서 실제로 쓰는 말을 쓴다: 집사, 주인, 댕댕이, 치즈냥(주황 고양이), 냥줍, 가출, 탈출. playpen 은 펜스, kitten 은 아기 고양이.
- 15~30자.
- 제목에 주인공(고양이, 댕댕이 등)이 반드시 들어간다. 본문이 대사뿐이고 장면 설명이 없으면 대사를 짧게 따와 "~하는 댕댕이" 처럼 주인공에 붙인다.

금지
- 번역투: "~시", "~의 모습", "~를 담은", "영상" 이라는 단어.
- 영어 문장·밈의 직역. 뜻을 살려 한국어답게 바꾼다.
- 지명, 해시태그, 플랫폼 이름(Loops 등), 사람 이름.
- 글에 없는 내용, 낚시성 과장("충격", "ㄷㄷ", "비참한 최후").
- 이모지, 따옴표, 마크다운, 설명. 제목만 출력한다.

예시
alt "An orange kitten tunnels under a plastic playpen and escapes while another cat watches" → 펜스 밑으로 땅굴 파서 탈옥한 아기 치즈냥ㅋㅋ
alt "A kitten rolls around on a gray sofa. Oops! she fell off!" → 소파에서 뒹굴다 결국 굴러떨어진 아기 고양이
본문 "When a dog greets you when you have returned from service" → 복무 마치고 돌아온 주인을 본 댕댕이 반응
본문 "One stick to rule them all, hiking" → 산책길에 막대기 하나로 세상 다 가진 댕댕이'
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/$NAME"
DRY_RUN=0; [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

fail() { echo "ERROR: $1" >&2; exit 3; }

[[ -f "$ENV_FILE" ]] || fail ".env not found: $ENV_FILE"
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a
: "${SLACK_BOT_TOKEN:?SLACK_BOT_TOKEN required in .env}"
: "${SLACK_CHANNEL:?SLACK_CHANNEL required in .env}"

TODAY=$(date +%Y-%m-%d)
HOLIDAY=$(curl -s --max-time 10 "https://hiworks-production.up.railway.app/hiworks/holiday?startDate=$TODAY&endDate=$TODAY" || true)
if echo "$HOLIDAY" | jq -e 'type == "array" and length > 0' > /dev/null 2>&1; then
  echo "공휴일 스킵"; exit 0
fi

mkdir -p "$STATE_DIR"
POSTED="$STATE_DIR/posted.txt"
touch "$POSTED"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

for tag in "${TAGS[@]}"; do
  max=""
  for _ in $(seq "$PAGES"); do
    page=$(curl -sf --max-time 15 "$INSTANCE/api/v1/timelines/tag/$tag?only_media=true&limit=40${max:+&max_id=$max}") || break
    echo "$page" | jq -c '.[]' >> "$TMP/posts.jsonl"
    max=$(echo "$page" | jq -r '.[-1].id // empty')
    [[ -n "$max" ]] || break
  done
done
[[ -s "$TMP/posts.jsonl" ]] || fail "Mastodon 에서 글을 하나도 못 가져왔다 ($INSTANCE)"

# 최근 MAX_AGE_DAYS 일 글 중 민감(CW) 표시된 글, 이미 올린 글은 제외하고 좋아요 순으로 정렬한다.
SINCE=$(date -u -d "$MAX_AGE_DAYS days ago" +%Y-%m-%dT%H:%M:%S)
jq -cs --rawfile posted "$POSTED" --arg since "$SINCE" '
  ($posted | split("\n")) as $seen
  | [ .[]
      | select(.created_at >= $since)
      | select((.sensitive | not) and (.spoiler_text // "") == "")
      | select(.uri as $u | $seen | index($u) | not)
      | . as $p
      | (.media_attachments | map(select(.type == "video")) | first) as $m
      | select($m != null)
      | {uri: $p.uri, link: ($p.url // $p.uri), fav: $p.favourites_count, video: $m.url,
         text: ($p.content | gsub("<[^>]*>"; " ") | gsub("\\s+"; " ")), alt: ($m.description // "")} ]
  | unique_by(.uri) | sort_by(-.fav) | .[:10][]' "$TMP/posts.jsonl" > "$TMP/candidates.jsonl"
[[ -s "$TMP/candidates.jsonl" ]] || fail "올릴 만한 새 영상이 없다"

while read -r c; do
  video_url=$(echo "$c" | jq -r '.video')
  ext="${video_url##*.}"; ext="${ext%%\?*}"
  file="$TMP/$NAME-$TODAY.$ext"
  curl -sfL --max-time 120 --max-filesize "$MAX_BYTES" -o "$file" "$video_url" || continue
  file -b --mime-type "$file" | grep -q '^video/' || continue

  fav=$(echo "$c" | jq -r '.fav'); link=$(echo "$c" | jq -r '.link')
  caption=""
  # 글·대체텍스트가 둘 다 비어 있으면 Haiku 가 지어낼 것밖에 없으니 제목 없이 올린다.
  if echo "$c" | jq -e '(.text + .alt) | test("\\S")' > /dev/null; then
    caption=$(echo "$c" | jq -r '"본문: \(.text | gsub("&#39;"; "'"'"'") | gsub("&quot;"; "\"") | gsub("&amp;"; "&"))\nalt: \(.alt)"' \
      | timeout 90 "$CLAUDE_BIN" -p --model haiku --tools "" --no-session-persistence --strict-mcp-config \
          --system-prompt "$TITLE_PROMPT" "이 채널은 ${ANIMAL} 채널이다. 제목:" 2>/dev/null \
      | tr '\n*' '  ' | sed 's/^ *//; s/ *$//' || true)
  fi
  msg="오늘의 $LABEL · 좋아요 ${fav}개"
  [[ -n "$caption" ]] && msg="*${caption}*"$'\n'"$msg"
  echo "picked: $fav fav | $link | $(wc -c < "$file") bytes"
  echo "$msg"
  if (( DRY_RUN )); then cp "$file" "/tmp/$NAME.$ext"; echo "dry-run: /tmp/$NAME.$ext"; exit 0; fi

  UP=$(curl -sS --max-time 10 -H "Authorization: Bearer $SLACK_BOT_TOKEN" --get \
    --data-urlencode "filename=$(basename "$file")" --data-urlencode "length=$(wc -c < "$file" | tr -d ' ')" \
    https://slack.com/api/files.getUploadURLExternal)
  [[ "$(echo "$UP" | jq -r '.ok')" == "true" ]] || fail "getUploadURLExternal: $(echo "$UP" | jq -r '.error // .')"

  curl -fsS --max-time 300 -F "file=@$file" "$(echo "$UP" | jq -r '.upload_url')" > /dev/null \
    || fail "file bytes upload failed"

  RESP=$(curl -sS --max-time 30 -X POST https://slack.com/api/files.completeUploadExternal \
    -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    --data "$(jq -n --arg fid "$(echo "$UP" | jq -r '.file_id')" --arg ch "$SLACK_CHANNEL" --arg c "$msg" --arg t "$TITLE" \
      '{files:[{id:$fid, title:$t}], channel_id:$ch, initial_comment:$c}')")
  [[ "$(echo "$RESP" | jq -r '.ok')" == "true" ]] || fail "Slack rejected: $(echo "$RESP" | jq -r '.error // .')"

  echo "$c" | jq -r '.uri' >> "$POSTED"
  echo "ok"
  exit 0
done < "$TMP/candidates.jsonl"

fail "후보 영상을 하나도 내려받지 못했다"
