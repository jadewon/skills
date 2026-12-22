#!/usr/bin/env bash
# cat-video-daily.sh — Mastodon 고양이 해시태그에서 좋아요가 가장 많은 영상을 골라 Slack 에 업로드한다.
# 선택·다운로드·업로드는 결정론 스크립트가 하고, 모델(기본 Haiku, --model 로 바꿈)은 두 가지만 한다: 후보 영상의 주인공이 고양이인지 판정(아래 "주인공 판정"),
# 글 내용 → 한국어 한 줄 제목. 그래서 스킬(claude -p /...)이 아니라 cron 에서 이 스크립트를 직접 실행한다.
# 제목용 Haiku 가 실패하거나 답이 한 줄 "TITLE: <제목>" 이 아니면 제목 없이 올린다. 주인공 판정용 Haiku 가 실패하면 그 후보는 올리지 않는다.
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
#     내려받기가 실패하거나("skip: <링크> | download failed") 받은 파일이 영상이 아닐 때("skip: <링크> | not a video (<mime>)")도 같다.
#     상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 으로 끝난다(cron 로그에 후보별 이유가 남는다).
#  buddies 에는 ffprobe 가 없어서 길이는 python3 표준 라이브러리로 MP4 헤더를 읽어 잰다(clip_check).
#
# 주인공 판정: 해시태그로 모으면 #CatsOfMastodon 이 붙은 다른 영상도 들어온다. 2026-12-21 에는 dog-video-daily 가 사슴 떼가
# 강을 건너는 42초 영상(강아지는 구석에 잠깐 나온다)을 좋아요 1등이라 그대로 올렸고, 이 스크립트도 고르는 방식이 같다.
# 그래서 내려받기 전에 후보마다 Haiku 에게 글 본문·해시태그·영상 대체텍스트(alt)를 주고
# 고양이가 영상의 주인공인지 묻는다(subject_check). 해시태그만으로는 통과하지 않는다.
# buddies 에는 ffmpeg 가 없어서 화면은 보지 않고 글로만 판정한다.
#     When it fires: 답이 한 줄짜리 "YES: <이유>" 가 아니거나("NO: …", 그 밖의 문장), 호출이 실패하거나, 해시태그를 뺀 본문과 alt 가 둘 다 비어 있으면
#     그 후보를 건너뛰고(stderr 에 "skip: <링크> | not mainly a cat: <이유>") 다음으로 좋아요가 많은 후보를 시도한다.
#     상위 10개가 모두 걸리면 아무것도 올리지 않고 exit 3 으로 끝난다 — Haiku 가 그 시각에 계속 실패하면(사용량 한도 등)
#     그날은 영상이 올라가지 않는다.
#
# usage: cat-video-daily.sh [--dry-run]   (--dry-run: 고르고 주인공 판정·내려받기·길이 확인까지만, Slack 전송 안 함)
#        cat-video-daily.sh --file-only --out-dir <dir> [--model <id>]
#   --file-only: 요청 때마다 한 편을 파일로만 받는다. .env·SLACK_*·공휴일 확인·Slack 호출이 없다. 후보 검색·주인공 판정·길이 확인·제목은
#     매일 실행과 같고, 고른 영상을 <dir> 에 복사한 뒤 stdout 마지막에 게시했을 메시지와 "file: <절대 경로>" 를 출력한다.
#     posted.txt(채널에 올린 것)와 file-only-posted.txt(이 모드로 받은 것)를 둘 다 빼고 고르며, 복사에 성공하면 file-only-posted.txt 에만 쌓는다.
#     매일 실행은 posted.txt 만 본다. 후보가 없으면 매일 실행과 같은 ERROR 줄과 exit 3.
#   --model <id>: 주인공 판정·제목용 claude 호출의 모델 (기본 haiku — cron 은 이 값으로 돈다).
# Git Bash(Windows)에서도 돈다: claude 는 CLAUDE_BIN 이 없으면 CLAUDE_BIN.exe 를 쓰고, 네이티브 jq.exe·python.exe 의 CRLF 출력은
# 아래 OSTYPE 분기에서 \r 을 지운다(jq 매뉴얼 --binary 항목: native jq.exe 는 LF 를 CRLF 로 바꾼다). Linux 에서는 그 분기를 타지 않는다.
set -euo pipefail

TAGS=(catsofmastodon caturday cats)
TITLE="오늘의 인기 냥영상"
LABEL="냥영상"
ANIMAL=고양이
SUBJECT="cat"
NAME=cat-video-daily
ENV_FILE="${CAT_DAILY_ENV:-$HOME/.config/cat-daily/.env}"

INSTANCE="${MASTODON_INSTANCE:-https://mastodon.social}"
PAGES=5
MAX_AGE_DAYS=7
MAX_BYTES=$((100 * 1024 * 1024))
MIN_SECONDS=10
CLAUDE_BIN="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
[[ ! -x "$CLAUDE_BIN" && -x "$CLAUDE_BIN.exe" ]] && CLAUDE_BIN="$CLAUDE_BIN.exe"
MODEL=haiku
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
- 이모지, 따옴표, 마크다운, 설명.

출력
- 정확히 한 줄: "TITLE: " 다음에 제목. 그 밖의 말(설명, 두 번째 줄, "제목:" 같은 머리말)은 쓰지 않는다.

예시
alt "An orange kitten tunnels under a plastic playpen and escapes while another cat watches" → TITLE: 펜스 밑으로 땅굴 파서 탈옥한 아기 치즈냥ㅋㅋ
alt "A kitten rolls around on a gray sofa. Oops! she fell off!" → TITLE: 소파에서 뒹굴다 결국 굴러떨어진 아기 고양이
본문 "When a dog greets you when you have returned from service" → TITLE: 복무 마치고 돌아온 주인을 본 댕댕이 반응
본문 "One stick to rule them all, hiking" → TITLE: 산책길에 막대기 하나로 세상 다 가진 댕댕이'
# 주인공 판정 프롬프트. 답은 기계가 읽는다: 답이 한 줄이고 "YES: <이유>" 꼴일 때만 통과(subject_check).
# 맨 YES 만 요구했더니 Haiku 가 "YES: a dog named …" 처럼 이유를 붙여 답했다(2026-12-21 실측) — 그래서 YES·NO 모두 이유를 붙이게 했다.
SUBJECT_PROMPT=$(cat <<EOF
You screen videos for a Slack channel whose readers want videos of a ${SUBJECT}. You get one Mastodon post: its text, its hashtags and the alt text of its video (a written description of what the video shows). You cannot see the video. Decide whether a ${SUBJECT} is the MAIN subject of the video.

Rules
- Hashtags alone do not count. People put #DogsOfMastodon or #CatsOfMastodon on any post they make, also on videos of other things. Use hashtags only to learn what kind of animal a named pet is (a post about "Luna" tagged with a ${SUBJECT} hashtag tells you Luna is a ${SUBJECT}).
- YES only when the text or the alt shows that the video is about a ${SUBJECT}: one or more ${SUBJECT}s are what the video shows, in the frame most of the time. A young animal counts (a puppy is a dog, a kitten is a cat). People may be in the video too, as long as the ${SUBJECT} is the focus.
- NO when the video is mainly about other animals (deer, birds, horses, another kind of pet), a landscape, a place, the weather, people, food, an object or a vehicle, even if a ${SUBJECT} appears briefly, in a corner or in the background, or the post was made on a ${SUBJECT} walk.
- The text alone is enough when it says what the video shows; a missing alt is not a reason for NO.
- When a ${SUBJECT} shares the video with another kind of animal, YES only if the text or the alt makes the ${SUBJECT} the focus.
- NO when neither the text nor the alt says what the video shows, or you are not sure.

Answer
- Exactly one line: "YES: " or "NO: ", then a reason of at most 12 English words.
- Nothing else: no second line, no markdown.

Examples
text "Morning walk", alt "A flock of geese crosses a park path; a ${SUBJECT} is visible at the edge for a moment" -> NO: mainly geese, the ${SUBJECT} appears only briefly
text "Zoomies before breakfast", alt "Milo the ${SUBJECT} runs laps around the living room and jumps onto the sofa" -> YES: Milo the ${SUBJECT} running around is the whole video
text "First time in the sea and he loves it", hashtags "#${SUBJECT}s", alt "" -> YES: text says the video shows the ${SUBJECT} in the sea
text "View from the top today", alt "A slow pan over snowy mountains and a frozen lake" -> NO: landscape video, no ${SUBJECT} described
text "Good morning everyone", alt "" -> NO: nothing says what the video shows
EOF
)
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/$NAME"
DRY_RUN=0; [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
FILE_ONLY=0; OUT_DIR=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --file-only) FILE_ONLY=1 ;;
    --out-dir) OUT_DIR="${args[i + 1]:-}"; i=$((i + 1)) ;;
    --model) MODEL="${args[i + 1]:-}"; i=$((i + 1)) ;;
  esac
done

fail() { echo "ERROR: $1" >&2; exit 3; }
usage() { echo "usage: $(basename "$0") [--dry-run] | --file-only --out-dir <dir> [--model <id>]" >&2; exit 2; }

[[ -n "$MODEL" && "$MODEL" != -* ]] || usage
# --out-dir belongs to --file-only; with the daily run it would be ignored while that run posts to Slack.
[[ -z "$OUT_DIR" ]] || (( FILE_ONLY )) || usage
if (( FILE_ONLY )); then
  [[ "$OUT_DIR" != -* ]] || usage
  [[ -n "$OUT_DIR" ]] || usage
  mkdir -p "$OUT_DIR" || fail "cannot create --out-dir: $OUT_DIR"
  OUT_DIR=$(cd "$OUT_DIR" && pwd)
fi

# Git Bash 의 네이티브 jq.exe·python.exe 는 줄 끝을 CRLF 로 낸다 — \r 이 URL·URI·상태 파일에 섞이지 않게 지운다. pipefail 이라 종료 코드는 유지된다.
if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
  jq() { command jq "$@" | tr -d '\r'; }
  python3() { command python3 "$@" | tr -d '\r'; }
fi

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

# subject_check <candidate json> — 글 본문(.body)·해시태그(.tags)·alt 로 Haiku 에게 주인공을 묻는다.
# 본문에서 해시태그를 뺀 나머지와 alt 가 둘 다 비어 있으면 판정할 거리가 없으니 묻지 않고 탈락시킨다.
# 통과(앞뒤 공백을 뺀 답이 한 줄이고 "YES: " 다음에 글자가 있음)면 exit 0, 아니면 이유(모델 답 또는 실패 사유)를 출력하고 exit 1.
# 호출 플래그와 성공 결과만 꺼내는 방식은 제목 호출과 같다 — CLI 오류 문장이 답으로 읽히지 않게 한다.
subject_check() {
  local c=$1 input answer pass_re='^YES: [^[:space:]]'
  if ! echo "$c" | jq -e '((.body | gsub("#[^\\s#]+"; "")) + .alt) | test("\\S")' > /dev/null; then
    echo "nothing to judge from (no text or alt)"
    return 1
  fi
  input=$(echo "$c" | jq -r '"text: \(.body)\nhashtags: \(.tags | map("#" + .) | join(" "))\nalt: \(.alt)"')
  answer=$(printf '%s\n' "$input" \
    | timeout 90 "$CLAUDE_BIN" -p --model "$MODEL" --tools "" --no-session-persistence --strict-mcp-config \
        --output-format json --system-prompt "$SUBJECT_PROMPT" "Is a $SUBJECT the main subject of this video? Answer:" 2>/dev/null \
    | jq -r 'select(.type == "result" and .subtype == "success" and .is_error == false) | .result // empty' 2>/dev/null) || true
  answer="${answer#"${answer%%[![:space:]]*}"}"; answer="${answer%"${answer##*[![:space:]]}"}"
  [[ "$answer" != *$'\n'* && "$answer" =~ $pass_re ]] && return 0
  printf '%s\n' "${answer:-no answer (claude call failed or returned an error)}" | tr '\n' ' ' | cut -c1-200
  return 1
}

# title_raw <candidate json> — 제목용 Haiku 호출. JSON 결과가 성공(result/success, is_error=false)일 때만 .result 를 출력한다.
# 평문 출력을 그대로 쓰던 때는 사용량 한도 같은 CLI 오류 문장("You've hit your 5-hour limit …")이 제목으로 올라갔다(2026-12-03·04).
title_raw() {
  echo "$1" | jq -r '"본문: \(.text | gsub("&#39;"; "'"'"'") | gsub("&quot;"; "\"") | gsub("&amp;"; "&"))\nalt: \(.alt)"' \
    | timeout 90 "$CLAUDE_BIN" -p --model "$MODEL" --tools "" --no-session-persistence --strict-mcp-config \
        --output-format json --system-prompt "$TITLE_PROMPT" "이 채널은 ${ANIMAL} 채널이다. TITLE: 한 줄로 답한다." 2>/dev/null \
    | jq -r 'select(.type == "result" and .subtype == "success" and .is_error == false) | .result // empty' 2>/dev/null || true
}

# title_parse <raw> — 앞뒤 공백을 뺀 답이 한 줄이고 "TITLE: " 다음에 글자가 있을 때만 그 뒤를 제목으로 출력한다(* 는 지운다).
# 그 밖의 답(두 번째 줄, 머리말 없음, 설명 문장)은 빈 출력 = 제목 없이 게시. 머리말 없이 받던 때는 "제목: …" 이나
# "… 그 장면을 살려서 씁니다. …" 같은 Haiku 의 설명이 제목에 섞였다(2026-12-21 dry-run 실측).
title_parse() {
  local raw=$1 t title_re='^TITLE: [^[:space:]]'
  raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"
  [[ "$raw" != *$'\n'* && "$raw" =~ $title_re ]] || return 0
  t="${raw#TITLE: }"; t="${t//\*/}"
  t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
  printf '%s\n' "$t"
}

# --file-only 는 Slack 에 올리지 않으니 .env 도 공휴일 확인도 쓰지 않는다.
if (( ! FILE_ONLY )); then
  [[ -f "$ENV_FILE" ]] || fail ".env not found: $ENV_FILE"
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
  : "${SLACK_BOT_TOKEN:?SLACK_BOT_TOKEN required in .env}"
  : "${SLACK_CHANNEL:?SLACK_CHANNEL required in .env}"
fi

TODAY=$(date +%Y-%m-%d)
if (( ! FILE_ONLY )); then
  HOLIDAY=$(curl -s --max-time 10 "https://hiworks-production.up.railway.app/hiworks/holiday?startDate=$TODAY&endDate=$TODAY" || true)
  if echo "$HOLIDAY" | jq -e 'type == "array" and length > 0' > /dev/null 2>&1; then
    echo "공휴일 스킵"; exit 0
  fi
fi

mkdir -p "$STATE_DIR"
POSTED="$STATE_DIR/posted.txt"
touch "$POSTED"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# 후보에서 뺄 글 URI 목록. 매일 실행은 posted.txt 만, --file-only 는 posted.txt + file-only-posted.txt 를 뺀다
# (요청끼리도, 채널에 이미 올라간 것과도 겹치지 않게). 사이의 echo 는 posted.txt 끝에 줄바꿈이 없을 때 두 줄이 붙지 않게 한다.
FILE_POSTED="$STATE_DIR/file-only-posted.txt"
SEEN="$POSTED"
if (( FILE_ONLY )); then
  touch "$FILE_POSTED"
  { cat "$POSTED"; echo; cat "$FILE_POSTED"; } > "$TMP/seen.txt"
  SEEN="$TMP/seen.txt"
fi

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
# text 는 제목용, body·tags 는 주인공 판정용이다. body 는 문장 속 해시태그가 "#violin" 처럼 붙은 채로 남게 태그를 지운다
# (text 처럼 태그를 공백으로 바꾸면 "# violin" 으로 갈라진다).
SINCE=$(date -u -d "$MAX_AGE_DAYS days ago" +%Y-%m-%dT%H:%M:%S)
jq -cs --rawfile posted "$SEEN" --arg since "$SINCE" --argjson min "$MIN_SECONDS" '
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
         text: ($p.content | gsub("<[^>]*>"; " ") | gsub("\\s+"; " ")), alt: ($m.description // ""),
         body: ($p.content | gsub("<br[^>]*>|</p>"; " ") | gsub("<[^>]*>"; "")
                | gsub("&#39;"; "'"'"'") | gsub("&quot;"; "\"") | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&amp;"; "&")
                | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ")),
         tags: [$p.tags[]?.name]} ]
  | unique_by(.uri) | sort_by(-.fav) | .[:10][]' "$TMP/posts.jsonl" > "$TMP/candidates.jsonl"
[[ -s "$TMP/candidates.jsonl" ]] || fail "올릴 만한 새 영상이 없다"

while read -r c; do
  if ! why=$(subject_check "$c"); then
    echo "skip: $(echo "$c" | jq -r '.link') | not mainly a $SUBJECT: $why" >&2
    continue
  fi
  video_url=$(echo "$c" | jq -r '.video')
  ext="${video_url##*.}"; ext="${ext%%\?*}"
  file="$TMP/$NAME-$TODAY.$ext"
  fav=$(echo "$c" | jq -r '.fav'); link=$(echo "$c" | jq -r '.link')
  if ! curl -sfL --max-time 120 --max-filesize "$MAX_BYTES" -o "$file" "$video_url"; then
    echo "skip: $link | download failed" >&2
    continue
  fi
  mime=$(file -b --mime-type "$file" 2>/dev/null) || mime=unknown
  if [[ "$mime" != video/* ]]; then
    echo "skip: $link | not a video ($mime)" >&2
    continue
  fi

  if ! secs=$(clip_check "$file" "$MIN_SECONDS" "$(echo "$c" | jq -r '.dur // empty')"); then
    echo "skip: $link | $secs" >&2
    continue
  fi
  caption=""
  # 글·대체텍스트가 둘 다 비어 있으면 Haiku 가 지어낼 것밖에 없으니 제목 없이 올린다.
  # 제목은 성공한 JSON 결과가 한 줄 "TITLE: <제목>" 일 때만 쓴다(title_raw → title_parse). 아니면 제목 없이 올린다.
  if echo "$c" | jq -e '(.text + .alt) | test("\\S")' > /dev/null; then
    caption=$(title_parse "$(title_raw "$c")")
  fi
  msg="오늘의 $LABEL · 좋아요 ${fav}개"
  [[ -n "$caption" ]] && msg="*${caption}*"$'\n'"$msg"
  echo "picked: $fav fav | $link | $(wc -c < "$file") bytes | ${secs}s"
  echo "$msg"
  if (( FILE_ONLY )); then
    out="$OUT_DIR/$NAME-$(date +%Y%m%d-%H%M%S).$ext"
    cp "$file" "$out" || fail "copy to $OUT_DIR failed"
    echo "$c" | jq -r '.uri' >> "$FILE_POSTED"
    echo "file: $out"
    exit 0
  fi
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

fail "올릴 수 있는 후보 영상이 없다 (주인공 판정 탈락, 내려받기 실패 또는 길이 기준 미달 — 위 skip: 줄 참고)"
