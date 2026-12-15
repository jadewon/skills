#!/usr/bin/env bash
# cat-video-daily.sh — Mastodon 고양이 해시태그에서 좋아요가 가장 많은 영상을 골라 Slack 에 업로드한다.
# 선택·다운로드·업로드는 결정론 스크립트가 하고, 글 내용 → 한국어 한 줄 제목만 Haiku 로 만든다.
# 그래서 스킬(claude -p /...)이 아니라 cron 에서 이 스크립트를 직접 실행한다. Haiku 가 실패하면 제목 없이 올린다.
#
# 소스: Mastodon 공개 해시태그 타임라인 (키/가입 불필요). favourites_count 가 좋아요 수다.
# 2026-11-19 조사 시 Reddit·Bluesky 는 403, Giphy 공개키는 BANNED, Pexels 는 신규 키 발급 중단이었다.
# 같은 영상을 다시 올리지 않도록 게시한 글 URI 를 상태 파일에 쌓는다.
#
# 길이 기준: 좋아요 순으로만 고르면 2~9초짜리 짧은 클립이 1등이 되어 "중간에 끊긴" 영상처럼 올라간다
# (2026-11-19~12-15 에 올린 19개 중 7개가 10초 미만, 12-03 은 1.9초 — 원본 API 길이가 그랬다). 그래서 두 번 거른다.
#  1) 후보 단계: API 의 meta.original.duration 이 MIN_SECONDS 미만인 글은 좋아요 순위에 넣지 않는다
#     (길이 정보가 없는 글은 넣고 2 에서 잰다).
#  2) 내려받은 뒤: 파일의 MP4 헤더(moov/mvhd)에서 실제 길이를 재서 MIN_SECONDS 미만이거나, API 길이의 90% 미만이거나,
#     파일이 박스 중간에서 끊겼거나, 길이를 읽을 수 없으면 올리지 않는다.
#     When it fires: 그 후보를 건너뛰고(stderr 에 "skip:" 와 이유) 다음으로 좋아요가 많은 후보를 시도한다.
#     상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 으로 끝난다(cron 로그에 후보별 이유가 남는다).
#  buddies 에는 ffprobe 가 없어서 길이는 python3 표준 라이브러리로 MP4 헤더를 읽어 잰다(clip_check).
#
# usage: cat-video-daily.sh [--dry-run]   (--dry-run: 고르고 내려받고 길이 확인까지만, Slack 전송 안 함)
set -euo pipefail

TAGS=(catsofmastodon caturday cats)
TITLE="오늘의 인기 냥영상"
LABEL="냥영상"
ANIMAL=고양이
NAME=cat-video-daily
ENV_FILE="${CAT_DAILY_ENV:-$HOME/.config/cat-daily/.env}"

INSTANCE="${MASTODON_INSTANCE:-https://mastodon.social}"
PAGES=5
MAX_AGE_DAYS=7
MAX_BYTES=$((100 * 1024 * 1024))
MIN_SECONDS=10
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

# clip_check <file> <min_seconds> [api_seconds] — 내려받은 MP4/MOV 의 길이를 moov/mvhd 에서 읽어 기준을 본다.
# 통과하면 잰 길이(초)를 출력하고 exit 0, 아니면 이유를 출력하고 exit 1.
# 최상위 박스가 파일 끝을 넘으면(다운로드가 박스 중간에서 끊김) 길이와 무관하게 실패다 —
# moov 가 앞에 있는 파일은 끊겨도 mvhd 길이는 온전하게 나오기 때문이다.
clip_check() {
  python3 -I - "$@" <<'PY'
import struct, sys

path, min_s = sys.argv[1], float(sys.argv[2])
api_s = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None

def boxes(f, start, end):
    pos = start
    while pos + 8 <= end:
        f.seek(pos)
        size, kind = struct.unpack(">I4s", f.read(8))
        head = 8
        if size == 1:
            size = struct.unpack(">Q", f.read(8))[0]
            head = 16
        elif size == 0:
            size = end - pos
        if size < head:
            raise ValueError(f"bad box size at {pos}")
        if pos + size > end:
            raise ValueError(f"box {kind!r} runs past end of file ({pos + size} > {end}) — truncated download or not an MP4")
        yield kind, pos + head, pos + size
        pos += size

def mvhd_seconds(f, end):
    # 최상위 박스를 끝까지 먼저 다 걷는다 — moov 를 찾자마자 멈추면 뒤의 mdat 가 끊긴 것을 못 본다.
    for kind, s, e in list(boxes(f, 0, end)):
        if kind != b"moov":
            continue
        for k, cs, _ in boxes(f, s, e):
            if k != b"mvhd":
                continue
            f.seek(cs)
            version = f.read(4)[0]
            if version == 1:
                f.seek(cs + 4 + 16)
                scale, dur = struct.unpack(">IQ", f.read(12))
                unknown = 0xFFFFFFFFFFFFFFFF
            else:
                f.seek(cs + 4 + 8)
                scale, dur = struct.unpack(">II", f.read(8))
                unknown = 0xFFFFFFFF
            if scale == 0 or dur == 0 or dur == unknown:
                return None
            return dur / scale
    return None

try:
    with open(path, "rb") as f:
        f.seek(0, 2)
        secs = mvhd_seconds(f, f.tell())
except (OSError, ValueError, struct.error, IndexError) as e:
    print(f"unreadable: {e}")
    sys.exit(1)
if secs is None:
    print("unreadable: no moov/mvhd duration")
    sys.exit(1)
if secs < min_s:
    print(f"too short: {secs:.2f}s < {min_s:g}s")
    sys.exit(1)
if api_s is not None and secs < api_s * 0.9:
    print(f"shorter than source: {secs:.2f}s < 90% of {api_s:.2f}s")
    sys.exit(1)
print(f"{secs:.2f}")
PY
}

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

# 최근 MAX_AGE_DAYS 일 글 중 민감(CW) 표시된 글, 이미 올린 글, API 길이가 MIN_SECONDS 미만인 영상은 제외하고
# 좋아요 순으로 정렬한다. 길이 필터는 .[:10] 앞에 있어야 짧은 클립이 상위 10자리를 차지하지 않는다.
SINCE=$(date -u -d "$MAX_AGE_DAYS days ago" +%Y-%m-%dT%H:%M:%S)
jq -cs --rawfile posted "$POSTED" --arg since "$SINCE" --argjson min "$MIN_SECONDS" '
  ($posted | split("\n")) as $seen
  | [ .[]
      | select(.created_at >= $since)
      | select((.sensitive | not) and (.spoiler_text // "") == "")
      | select(.uri as $u | $seen | index($u) | not)
      | . as $p
      | (.media_attachments | map(select(.type == "video")) | first) as $m
      | select($m != null)
      | ($m.meta.original.duration // null) as $d
      | select($d == null or $d >= $min)
      | {uri: $p.uri, link: ($p.url // $p.uri), fav: $p.favourites_count, video: $m.url, dur: $d,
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
  if ! secs=$(clip_check "$file" "$MIN_SECONDS" "$(echo "$c" | jq -r '.dur // empty')"); then
    echo "skip: $link | $secs" >&2
    continue
  fi
  caption=""
  # 글·대체텍스트가 둘 다 비어 있으면 Haiku 가 지어낼 것밖에 없으니 제목 없이 올린다.
  # 제목은 JSON 결과의 성공(result/success, is_error=false) 응답에서만 꺼낸다. 평문 출력을 그대로 쓰던 때는
  # 사용량 한도 같은 CLI 오류 문장("You've hit your 5-hour limit …")이 제목으로 올라갔다(2026-12-03·04).
  if echo "$c" | jq -e '(.text + .alt) | test("\\S")' > /dev/null; then
    caption=$(echo "$c" | jq -r '"본문: \(.text | gsub("&#39;"; "'"'"'") | gsub("&quot;"; "\"") | gsub("&amp;"; "&"))\nalt: \(.alt)"' \
      | timeout 90 "$CLAUDE_BIN" -p --model haiku --tools "" --no-session-persistence --strict-mcp-config \
          --output-format json --system-prompt "$TITLE_PROMPT" "이 채널은 ${ANIMAL} 채널이다. 제목:" 2>/dev/null \
      | jq -r 'select(.type == "result" and .subtype == "success" and .is_error == false) | .result // empty' 2>/dev/null \
      | tr '\n*' '  ' | sed 's/^ *//; s/ *$//' || true)
  fi
  msg="오늘의 $LABEL · 좋아요 ${fav}개"
  [[ -n "$caption" ]] && msg="*${caption}*"$'\n'"$msg"
  echo "picked: $fav fav | $link | $(wc -c < "$file") bytes | ${secs}s"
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

fail "올릴 수 있는 후보 영상이 없다 (내려받기 실패 또는 길이 기준 미달 — 위 skip: 줄 참고)"
