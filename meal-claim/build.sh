#!/bin/bash
# meal-claim/build.sh — 식대 청구서 빌드 스크립트
# 사용법: bash meal-claim/build.sh
# 의존 도구: bash, awk, base64, stat, find (Git Bash에 기본 포함)

set -euo pipefail

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
# 상위 폴더(my-agent)에서 작업하고, meal-claim/의 파일을 참조
WORK_DIR="$(pwd)"
cd "$WORK_DIR"

# ---- 1. 입력 폴더 확인 ----
if [ ! -f "$BASE_DIR/input-path.txt" ]; then
  echo "오류: meal-claim/input-path.txt가 없습니다." >&2
  exit 1
fi
INPUT_PATH="$(cat "$BASE_DIR/input-path.txt" | tr -d '\r')"
if [ ! -d "$INPUT_PATH" ]; then
  echo "오류: 입력 폴더 '$INPUT_PATH'가 없습니다." >&2
  exit 1
fi

# ---- 2. 입력 폴더 이미지 목록과 items.csv 원본 파일 목록 비교 ----
# 입력 폴더에서 png/jpg/jpeg 파일 찾기 (소문자/대문자 구분 없음, 하위 폴더 제외)
INPUT_IMAGES=$(find "$INPUT_PATH" -maxdepth 1 -type f \
  \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \) -print0 |
  sort -z |
  xargs -0 -I{} basename {} 2>/dev/null | sort)

# items.csv에서 원본 파일 열(2열) 추출 (중복 제거)
if [ -f inbox/items.csv ]; then
  CSV_FILES=$(awk -F, 'NR>1 { print $2 }' inbox/items.csv | sort -u)
else
  CSV_FILES=""
fi

# 비교: 집합 차이 계산 (INPUT_IMAGES에만 있고 CSV_FILES에 없는 것, 그 반대)
# diff로 비교하려면 두 목록을 파일로 만든다
TMP_DIR=$(mktemp -d)
echo "$INPUT_IMAGES" > "$TMP_DIR/input_files.txt"
echo "$CSV_FILES" > "$TMP_DIR/csv_files.txt"

# 양쪽 모두에 없는 파일 찾기
ONLY_IN_INPUT=$(comm -23 "$TMP_DIR/input_files.txt" "$TMP_DIR/csv_files.txt")
ONLY_IN_CSV=$(comm -13 "$TMP_DIR/input_files.txt" "$TMP_DIR/csv_files.txt")

if [ -n "$ONLY_IN_INPUT" ] || [ -n "$ONLY_IN_CSV" ]; then
  echo "오류: 입력 폴더 이미지와 items.csv 원본 파일 목록이 다릅니다." >&2
  if [ -n "$ONLY_IN_INPUT" ]; then
    echo "입력 폴더에는 있지만 items.csv에 없는 파일:" >&2
    echo "$ONLY_IN_INPUT" >&2
  fi
  if [ -n "$ONLY_IN_CSV" ]; then
    echo "items.csv에는 있지만 입력 폴더에 없는 파일:" >&2
    echo "$ONLY_IN_CSV" >&2
  fi
  # 이전 결과 정리
  rm -f work/result.csv app/index.html
  rm -rf "$TMP_DIR"
  exit 1
fi
rm -rf "$TMP_DIR"

# ---- 이전 result.csv와 app/index.html 삭제 (새 빌드 시작) ----
rm -f work/result.csv app/index.html

# ---- 3. SKILL.md 규칙 4~8 적용 (awk로 처리) ----
# items.csv 열: 파일,원본 파일,크기,화면 종류,날짜,시각,가맹점,금액,거래유형,결제번호
# 금액 열의 쉼표 제거 함수
clean_amount() {
  echo "$1" | tr -d ','
}

# 결과 CSV 생성 (work/result.csv)
# 열: 파일,날짜,가맹점,결과,인정 금액,이유
mkdir -p work

awk -F, '
BEGIN {
  OFS = ","
  # 하루 한도 12000원
  DAILY_LIMIT = 12000
}
NR == 1 { next }  # 헤더 건너뛰기

{
  # 원본 문자열 보존 (CSV 이스케이프 처리 전)
  raw_file = $1
  orig_file = $2
  size = $3
  screen_type = $4
  # 화면 종류는 영수증, 결제 내역, 기타 세 가지만 허용
  if (screen_type != "영수증" && screen_type != "결제 내역" && screen_type != "기타") {
    print "오류: items.csv의 화면 종류가 올바르지 않습니다: " screen_type > "/dev/stderr"
    print "허용되는 값: 영수증, 결제 내역, 기타" > "/dev/stderr"
    exit 1
  }
  date_raw = $5
  time_val = $6
  merchant = $7
  amount_raw = $8
  txn_type = $9
  payment_no = $10

  # 영수증/결제 내역은 거래유형과 날짜 형식을 검사 (기타 화면은 검사 안 함)
  if (screen_type == "영수증" || screen_type == "결제 내역") {
    if (txn_type != "승인" && txn_type != "취소") {
      print "오류: items.csv " NR "번째 줄(" raw_file ")의 거래유형이 승인/취소가 아닙니다: " txn_type > "/dev/stderr"
      exit 1
    }
    if (date_raw !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
      print "오류: items.csv " NR "번째 줄(" raw_file ")의 날짜가 연-월-일 형식이 아닙니다: " date_raw > "/dev/stderr"
      exit 1
    }
  }

  # 금액 쉼표 제거, "원" 제거 및 숫자화
  gsub(/,/, "", amount_raw)
  gsub(/원/, "", amount_raw)
  gsub(/^-/, "", amount_raw)  # 음수 기호 제거 (지출 표시)
  amount = amount_raw + 0

  # 날짜 정규화: YYYY-MM-DD 또는 YY.MM.DD 형태 → YYYY-MM-DD
  # 항목이 "2026.12.01" 또는 "12.01" 등일 수 있음
  # 연도가 없으면 영수증에서 가져온다 (나중에 병합 단계에서 처리)

  # 화면 종류별 분류
  # 영수증: "영수증"
  # 목록: "결제 내역"
  # 기타: 그 외 (쿠폰 등)

  # 규칙 5: 취소는 청구에서 제외
  # 규칙 5: 결제번호가 같으면 한 건만 청구 (중복 제거는 아래 merge 단계에서)

  # 임시 저장: 모든 거래를 메모리에 축적
  # 각 배열은 같은 인덱스 n을 사용하지만, 덮어쓰지 않도록 한 번에 저장
  n++
  key = date_raw "|" time_val "|" merchant "|" amount
  transactions[n] = $0
  dates[n] = date_raw
  times[n] = time_val
  merchants[n] = merchant
  amounts[n] = amount
  abs_amounts[n] = (amount < 0 ? -amount : amount)
  types[n] = txn_type
  screen_types[n] = screen_type
  files[n] = raw_file
  orig_files[n] = orig_file
  payment_nos[n] = payment_no
  keys[n] = key
}

END {
  # ---- 규칙 4: 여러 목록 합치기 ----
  # 목록(결제 내역) 화면에서 온 거래들만 모은다
  # 목록 거래: screen_type == "결제 내역"
  # 중복 제거: 날짜+시각+가맹점+금액(절댓값)이 모두 같으면 한 번만

  # 먼저 영수증 거래(승인/취소)와 목록 거래를 분리
  receipt_count = 0
  list_count = 0
  other_count = 0

  for (i = 1; i <= n; i++) {
    if (screen_types[i] == "영수증") {
      receipt_count++
      receipt_idx[receipt_count] = i
    } else if (screen_types[i] == "결제 내역") {
      list_count++
      list_idx[list_count] = i
    } else {
      other_count++
      other_idx[other_count] = i
    }
  }

  # ---- 규칙 4.2: 목록 중복 제거 (날짜+시각+가맹점+금액 동일) ----
  # 목록에서 중복 거래 제거
  list_unique_count = 0
  for (i = 1; i <= list_count; i++) {
    idx = list_idx[i]
    is_dup = 0
    for (j = 1; j <= list_unique_count; j++) {
      uidx = list_unique_idx[j]
      # 날짜, 시각, 가맹점, 금액(절댓값) 비교
      if (dates[idx] == dates[uidx] && times[idx] == times[uidx] &&
          merchants[idx] == merchants[uidx] && abs_amounts[idx] == abs_amounts[uidx]) {
        is_dup = 1
        break
      }
    }
    if (!is_dup) {
      list_unique_count++
      list_unique_idx[list_unique_count] = idx
    }
  }

  # ---- 규칙 4.5: 영수증과 목록이 섞여 있으면 영수증 기준으로 맞춤 ----
  # 영수증 거래와 목록 거래를 대조하여 매칭되는 목록 거래를 식별
  # 매칭 기준: 날짜+시각+가맹점+금액(절댓값) 일치

  # 영수증에서 승인된 거래와 취소된 거래 추출
  receipt_approve_count = 0
  receipt_cancel_count = 0
  for (i = 1; i <= receipt_count; i++) {
    idx = receipt_idx[i]
    if (types[idx] == "승인") {
      receipt_approve_count++
      ra_idx[receipt_approve_count] = idx
    } else if (types[idx] == "취소") {
      receipt_cancel_count++
      rc_idx[receipt_cancel_count] = idx
    }
  }

  # 목록의 각 거래가 영수증에 있는지 확인
  # 매칭된 목록 거래는 receipt_matched 목록에 저장
  receipt_matched_count = 0
  for (i = 1; i <= list_unique_count; i++) {
    idx = list_unique_idx[i]
    matched = 0
    # 승인된 목록 거래는 승인 영수증과 매칭
    if (types[idx] == "승인") {
      for (j = 1; j <= receipt_approve_count; j++) {
        ridx = ra_idx[j]
        if (dates[idx] == dates[ridx] && times[idx] == times[ridx] &&
            merchants[idx] == merchants[ridx] &&
            abs_amounts[idx] == abs_amounts[ridx]) {
          matched = 1
          break
        }
      }
    } else if (types[idx] == "취소") {
      # 취소된 목록 거래는 취소 영수증과 매칭
      for (j = 1; j <= receipt_cancel_count; j++) {
        ridx = rc_idx[j]
        if (dates[idx] == dates[ridx] && times[idx] == times[ridx] &&
            merchants[idx] == merchants[ridx] &&
            abs_amounts[idx] == abs_amounts[ridx]) {
          matched = 1
          break
        }
      }
    }
    if (matched) {
      receipt_matched_count++
      receipt_matched[receipt_matched_count] = idx
    }
  }

  # ---- 규칙 5: 판정 ----
  # 영수증만 청구 대상. 목록은 영수증과 매칭되면 청구, 아니면 증빙 없음
  # 취소는 제외. 기타 화면(쿠폰 등)은 제외.

  # 결과 저장을 위한 자료구조
  result_count = 0

  # --- 영수증 처리 (승인만 청구, 취소는 제외, 결제번호 중복 제거) ---
  # 결제번호 기준 중복 제거 (같은 결제번호의 승인은 한 번만)
  pay_no_seen_count = 0

  for (i = 1; i <= receipt_count; i++) {
    idx = receipt_idx[i]
    txn = types[idx]
    pay_no = payment_nos[idx]
    amt = amounts[idx]
    d = dates[idx]
    t = times[idx]
    m = merchants[idx]
    f = files[idx]

    if (txn == "취소") {
      # 취소: 청구 제외, result.csv에는 취소로 기록
      result_count++
      result_file[result_count] = f
      result_date[result_count] = d
      result_time[result_count] = t
      result_merchant[result_count] = m
      result_status[result_count] = "취소"
      result_amount[result_count] = 0
      result_orig[result_count] = amt
      result_reason[result_count] = "취소"
    } else if (txn == "승인") {
      # 결제번호 중복 확인 (결제번호가 비어 있으면 중복으로 보지 않음)
      dup = 0
      if (pay_no != "" && pay_no != "-") {
        for (j = 1; j <= pay_no_seen_count; j++) {
          if (pay_no_seen[j] == pay_no) {
            dup = 1
            break
          }
        }
      }
      if (dup) {
        # 중복 결제번호: 청구에서 제외
        result_count++
        result_file[result_count] = f
        result_date[result_count] = d
        result_time[result_count] = t
        result_merchant[result_count] = m
        result_status[result_count] = "제외"
        result_amount[result_count] = 0
        result_orig[result_count] = amt
        result_reason[result_count] = "중복"
      } else {
        pay_no_seen_count++
        pay_no_seen[pay_no_seen_count] = pay_no
        # 승인: 청구 대상 (하루 한도는 아래에서 적용)
        result_count++
        result_file[result_count] = f
        result_date[result_count] = d
        result_merchant[result_count] = m
        result_status[result_count] = "승인"
        result_time[result_count] = t
        result_merchant[result_count] = m
        result_amount[result_count] = amt  # 초기값, 하루 한도는 아래서 조정
        result_orig[result_count] = amt
        result_reason[result_count] = "영수증 승인"
        # 하루 한도 추적용
        result_day_idx[result_count] = d
        result_orig_amount[result_count] = amt
      }
    }
  }

  # --- 목록 처리 ---
  # matched 목록 거래: 영수증과 매칭됨 → 청구 대상 (이미 영수증에 포함됨, 목록에 별도 기록 없음)
  # unmatched 목록 거래: 증빙 없음

  # matched 목록 거래 ID 수집
  matched_id_count = 0
  for (i = 1; i <= receipt_matched_count; i++) {
    matched_id_count++
    matched_id[matched_id_count] = receipt_matched[i]
  }

  # unmatched 목록 거래 → 증빙 없음 (거래마다 한 줄, 취소 거래는 제외)
  for (i = 1; i <= list_unique_count; i++) {
    idx = list_unique_idx[i]
    # 취소 거래는 증빙 없음이 아니라 영수증과 매칭 여부만 확인
    if (types[idx] == "취소") {
      continue
    }
    is_matched = 0
    for (j = 1; j <= matched_id_count; j++) {
      if (matched_id[j] == idx) {
        is_matched = 1
        break
      }
    }
    if (!is_matched) {
      # 증빙 없음
      result_count++
      result_file[result_count] = files[idx]  # 목록 파일명
      result_date[result_count] = dates[idx]
      result_time[result_count] = times[idx]
      result_merchant[result_count] = merchants[idx]
      result_status[result_count] = "증빙 없음"
      result_amount[result_count] = 0
      result_orig[result_count] = (amounts[idx] < 0 ? -amounts[idx] : amounts[idx])
      result_reason[result_count] = "증빙 없음"
    }
  }

  # --- 기타 화면 처리 (영수증 아님) ---
  for (i = 1; i <= other_count; i++) {
    idx = other_idx[i]
    result_count++
    result_file[result_count] = files[idx]
    result_date[result_count] = dates[idx]
    result_time[result_count] = times[idx]
    result_merchant[result_count] = merchants[idx]
    result_status[result_count] = "제외"
    result_amount[result_count] = 0
    result_orig[result_count] = (amounts[idx] < 0 ? -amounts[idx] : amounts[idx])
    result_reason[result_count] = "영수증 아님"
  }

  # 승인 거래만 모아 (날짜, 시각) 기준 삽입 정렬한 인덱스를 만든다
  appr_idx_count = 0
  for (i = 1; i <= result_count; i++) {
    if (result_status[i] == "승인") {
      appr_idx_count++
      appr_idx[appr_idx_count] = i
    }
  }

  for (a = 2; a <= appr_idx_count; a++) {
    key_i = appr_idx[a]
    key_d = result_date[key_i]
    key_t = result_time[key_i]
    b = a - 1
    while (b >= 1) {
      p = appr_idx[b]
      if (result_date[p] < key_d || (result_date[p] == key_d && result_time[p] <= key_t)) break
      appr_idx[b+1] = appr_idx[b]
      b--
    }
    appr_idx[b+1] = key_i
  }

  # 날짜별로 12,000원까지 차례로 인정, 남는 금액은 0원
  day_remaining = ""
  for (a = 1; a <= appr_idx_count; a++) {
    i = appr_idx[a]
    d = result_date[i]
    if (day_remaining != d) {
      day_remaining = d
      day_left = DAILY_LIMIT
    }
    orig = result_orig_amount[i]
    credit = (orig < day_left ? orig : day_left)
    if (credit < 0) credit = 0
    result_amount[i] = credit
    if (credit < orig) {
      result_reason[i] = "한도 초과(" orig "원 중 " credit "원 인정)"
    } else {
      result_reason[i] = "영수증 승인"
    }
    day_left -= credit
  }


  # ---- 결과 CSV 출력 ----
  # 파일,날짜,가맹점,결과,인정 금액,이유 (기존 열 유지)
  # CSV에는 쉼표 없는 금액 출력 (나중에 읽을 때 파싱 error 방지)
  print "파일,날짜,가맹점,결과,인정 금액,이유"
  for (i = 1; i <= result_count; i++) {
    amt = result_amount[i]
    amt_str = sprintf("%d", amt)
    print result_file[i] "," result_date[i] "," result_merchant[i] "," result_status[i] "," amt_str "," result_reason[i]
  }

  # ---- HTML 표용 전체 CSV (시각·원래 금액 포함) ----
  # 파일,날짜,시각,가맹점,결과,원래 금액,인정 금액,이유
  print "파일,날짜,시각,가맹점,결과,원래 금액,인정 금액,이유" > "work/result_full.csv"
  for (i = 1; i <= result_count; i++) {
    amt = result_amount[i]
    amt_str = sprintf("%d", amt)
    orig_str = sprintf("%d", result_orig[i])
    print result_file[i] "," result_date[i] "," result_time[i] "," result_merchant[i] "," result_status[i] "," orig_str "," amt_str "," result_reason[i] > "work/result_full.csv"
  }
}
' inbox/items.csv > work/result.csv

# ---- 4. template.html에 내용을 채워 app/index.html 생성 ----
# work/result.csv에서 필요한 정보 추출

# 상태 결정
# 미완성: 빠진 영수증(증빙 없음)이 1건 이상일 때
# 제출 가능: 그 외. 결제 내역이 없으면 대조하지 않고 제출 가능

HAS_EVIDENCE_NONE=$(awk -F, 'NR>1 && $4=="증빙 없음" { found=1 } END { exit !found }' work/result.csv && echo 1 || echo 0)
HAS_CANCEL=$(awk -F, 'NR>1 && $4=="취소" { found=1 } END { exit !found }' work/result.csv && echo 1 || echo 0)
HAS_EXCLUDED=$(awk -F, 'NR>1 && $4=="제외" { found=1 } END { exit !found }' work/result.csv && echo 1 || echo 0)

# 목록 파일 개수 확인 (결제 내역 화면) — items.csv에서 화면 종류가 "결제 내역"인 원본 파일 수
LIST_FILE_COUNT=$(awk -F, 'NR>1 && $4=="결제 내역" { seen[$2]=1 } END { n=0; for (k in seen) n++; print n }' inbox/items.csv)

# 증빙 없음 거래 건수 (목록에만 있고 영수증 없는 거래)
EVIDENCE_NONE_COUNT=$(awk -F, 'NR>1 && $4=="증빙 없음" { count++ } END { print count+0 }' work/result.csv)

# 상태 결정
# 빠진 영수증이 1건 이상이면 미완성, 아니면 제출 가능
# 결제 내역이 없으면 대조하지 않으므로 제출 가능
if [ "$EVIDENCE_NONE_COUNT" -gt 0 ]; then
  STATUS="미완성"
else
  STATUS="제출 가능"
fi

# 청구액 계산: 승인 건의 인정 금액 합계 (하루 한도 적용 후)
CLAIM_AMOUNT=$(awk -F, 'NR>1 && $4=="승인" { gsub(/,/, "", $5); sum += $5 } END { print sum+0 }' work/result.csv)

# 금액 포맷: 쉼표 포함
if [ "$CLAIM_AMOUNT" -ge 1000 ] 2>/dev/null; then
  CLAIM_AMOUNT_STR=$(echo "$CLAIM_AMOUNT" | awk '{ n=length($1); s=$1; while(n>3){s=substr(s,1,n-3)","substr(s,n-2); n-=3} print s }')
else
  CLAIM_AMOUNT_STR="${CLAIM_AMOUNT}"
fi

# 읽은 이미지 수: items.csv의 서로 다른 원본 파일 수 (거래 줄 수가 아님)
IMAGES_READ=$(awk -F, 'NR>1 { seen[$2]=1 } END { n=0; for (k in seen) n++; print n }' inbox/items.csv)

# ---- 날짜순 정렬: 결과 CSV를 날짜순으로 정렬 ----
# 헤더(제목 줄)는 빼고 데이터 행만 정렬한 뒤 헤더를 다시 붙인다
sort -t, -k2,2 -k3,3 <(tail -n +2 work/result.csv) > work/result_sorted_data.csv
echo "파일,날짜,가맹점,결과,인정 금액,이유" > work/result_final.csv
cat work/result_sorted_data.csv >> work/result_final.csv
rm -f work/result_sorted_data.csv

# HTML 표용 전체 CSV도 날짜순 정렬 (파일,날짜,시각,가맹점,결과,원래 금액,인정 금액,이유)
sort -t, -k2,2 -k3,3 <(tail -n +2 work/result_full.csv) > work/result_full_sorted_data.csv
echo "파일,날짜,시각,가맹점,결과,원래 금액,인정 금액,이유" > work/result_full_final.csv
cat work/result_full_sorted_data.csv >> work/result_full_final.csv
rm -f work/result_full_sorted_data.csv

# ---- 인정 금액 합계 (승인만) ----
APPROVED_SUM=$(awk -F, 'NR>1 && $4=="승인" { gsub(/,/, "", $5); sum += $5 } END { printf "%d", sum+0 }' work/result_final.csv)
# 합계에도 1,000 단위 쉼표
if [ "$APPROVED_SUM" -ge 1000 ] 2>/dev/null; then
  APPROVED_SUM=$(echo "$APPROVED_SUM" | awk '{ n=length($1); s=$1; while(n>3){s=substr(s,1,n-3)","substr(s,n-2); n-=3} print s }')
fi

# ---- template.html 채우기 ----
# template.html을 읽어서 데이터 삽입

# HTML 이스케이프 함수
html_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  echo "$s"
}

# 템플릿 읽기
TEMPLATE=$(cat "$BASE_DIR/template.html")

# 상태 뱃지 클래스
if [ "$STATUS" = "제출 가능" ]; then
  STATUS_CLASS="status-ready"
elif [ "$STATUS" = "미완성" ]; then
  STATUS_CLASS="status-missing"
else
  STATUS_CLASS="status-missing"
fi

# 상태 텍스트 색상
if [ "$STATUS" = "제출 가능" ]; then
  STATUS_TEXT_COLOR="#155724"
else
  STATUS_TEXT_COLOR="#856404"
fi

# 현재 시각 (PC 시각 그대로, TZ 없이)
CREATED_AT=$(date '+%Y-%m-%d %H:%M:%S')

# ---- 증빙 표 행 생성 ----
# result_full.csv(시각·원래 금액 포함)를 읽어서 표 행 생성 (날짜순)
EVIDENCE_TABLE_ROWS=""
MISSING_RECEIPTS_HTML=""
MISSING_RECEIPTS_COUNT=0

# 증빙 없음 목록 생성 (맨 위 안내용)
EVIDENCE_NONE_LIST=""
EVIDENCE_NONE_FIRST=1

# result_full.csv: 파일,날짜,시각,가맹점,결과,원래 금액,인정 금액,이유
while IFS=',' read -r file date time merchant result orig_amount amount reason; do
  # 헤더 건너뛰기
  if [ "$file" = "파일" ]; then
    continue
  fi

  # 금액 숫자화 (쉼표 제거)
  amt_num=$(echo "$amount" | tr -d ',')
  orig_num=$(echo "$orig_amount" | tr -d ',')

  # HTML 이스케이프
  file_esc=$(html_escape "$file")
  date_esc=$(html_escape "$date")
  time_esc=$(html_escape "$time")
  merchant_esc=$(html_escape "$merchant")
  result_esc=$(html_escape "$result")
  reason_esc=$(html_escape "$reason")
  orig_amount_esc=$(html_escape "$orig_amount")
  amount_esc=$(html_escape "$amount")

  # 원래 금액/인정 금액 표시용: 1,000 단위 쉼표
  orig_fmt=$(echo "$orig_num" | awk '{ n=length($1); s=$1; while(n>3){s=substr(s,1,n-3)","substr(s,n-2); n-=3} print s }')
  orig_disp="${orig_fmt}원"
  amount_fmt=$(echo "$amt_num" | awk '{ n=length($1); s=$1; while(n>3){s=substr(s,1,n-3)","substr(s,n-2); n-=3} print s }')
  amount_disp="${amount_fmt}원"
  # 영수증 이미지는 input-path.txt 폴더 원본을 먼저, 없을 때만 inbox에서 찾는다
  if [ "$result" = "증빙 없음" ]; then
    # 증빙 없음: 표에 넣지 않고 맨 위 안내에 날짜·시각·가맹점·원래 금액
    if [ "$EVIDENCE_NONE_FIRST" -eq 1 ]; then
      EVIDENCE_NONE_LIST="<li>${date_esc} ${time_esc} · ${merchant_esc} · ${orig_disp} — 증빙 영수증 필요</li>"
      EVIDENCE_NONE_FIRST=0
    else
      EVIDENCE_NONE_LIST="${EVIDENCE_NONE_LIST}
<li>${date_esc} ${time_esc} · ${merchant_esc} · ${orig_disp} — 증빙 영수증 필요</li>"
    fi
  elif [ "$reason" != "영수증 아님" ]; then
    # 표에 포함: 승인/취소/중복
    img_b64=""
    img_path=""
    if [ -f "$INPUT_PATH/$file" ]; then
      img_path="$INPUT_PATH/$file"
    else
      for inbox_dir in inbox/*/; do
        if [ -d "$inbox_dir" ]; then
          found_img=$(find "$inbox_dir" -maxdepth 1 -name "$file" -print -quit 2>/dev/null || true)
          if [ -n "$found_img" ]; then
            img_path="$found_img"
            break
          fi
        fi
      done
    fi
    if [ -n "$img_path" ] && [ -f "$img_path" ]; then
      img_b64=$(base64 -w 0 "$img_path")
    fi

    if [ "$result" = "승인" ]; then
      amount_cell="${amount_disp}"
      note=""
    elif [ "$result" = "취소" ]; then
      amount_cell="0원"
      note="취소"
    else
      amount_cell="0원"
      note="중복"
    fi

    if [ -n "$img_b64" ]; then
      img_cell="<td><img src=\"data:image/png;base64,${img_b64}\" alt=\"${file_esc}\" style=\"width:90px;height:auto;cursor:zoom-in\" onclick=\"openImage(this)\"></td>"
    else
      img_cell="<td>-</td>"
    fi

    EVIDENCE_TABLE_ROWS="${EVIDENCE_TABLE_ROWS}
      <tr>
        <td class=\"nowrap\">${date_esc}</td>
        <td class=\"amount-cell nowrap\">${orig_disp}</td>
        <td class=\"amount-cell\">${amount_cell}</td>
        ${img_cell}
        <td>${note}</td>
      </tr>"
  fi
  # 영수증이 아닌 화면(제외 + 영수증 아님)은 표에 넣지 않음
done < work/result_full_final.csv

# ---- 알림: 빠진 영수증 정보 ----
# 증빙 없음 거래가 있으면 "영수증 n장이 없어요" 메시지
# 결제 내역이 없으면 대조하지 않았다는 안내만 보여 줌
if [ "$EVIDENCE_NONE_COUNT" -gt 0 ]; then
  MISSING_RECEIPTS_COUNT=$EVIDENCE_NONE_COUNT
  MISSING_RECEIPTS_HTML="<div class=\"note\" style=\"background:#f8d7da;border-left-color:#dc3545;color:#721c24\">
    <strong>영수증 ${MISSING_RECEIPTS_COUNT}장이 없어요.</strong><br>
    receipts 폴더에 아래 거래의 영수증을 올리고 다시 <strong>\"영수증 정리해 줘\"</strong>라고 해 주세요.<br>
    ${EVIDENCE_NONE_LIST}
  </div>"
elif [ "$LIST_FILE_COUNT" -eq 0 ]; then
  MISSING_RECEIPTS_HTML="<div style=\"color:#888;font-size:12px;margin:8px 0 12px\">결제 내역을 함께 올리면 빠진 영수증도 확인해 드려요.</div>"
fi

# ---- 템플릿 치환 ----
# placeholder 교체: 값을 큰따옴표로 감싸 & 등 특수문자가 깨지지 않게 함
HTML_OUTPUT="${TEMPLATE}"

HTML_OUTPUT="${HTML_OUTPUT//@@STATUS@@/"$STATUS"}"
HTML_OUTPUT="${HTML_OUTPUT//@@STATUS_CLASS@@/"$STATUS_CLASS"}"
HTML_OUTPUT="${HTML_OUTPUT//@@STATUS_TEXT_COLOR@@/"$STATUS_TEXT_COLOR"}"
HTML_OUTPUT="${HTML_OUTPUT//@@CLAIM_AMOUNT@@/"$CLAIM_AMOUNT_STR"}"
HTML_OUTPUT="${HTML_OUTPUT//@@IMAGES_READ@@/"$IMAGES_READ"}"
HTML_OUTPUT="${HTML_OUTPUT//@@CREATED_AT@@/"$CREATED_AT"}"
HTML_OUTPUT="${HTML_OUTPUT//@@EVIDENCE_TABLE_ROWS@@/"$EVIDENCE_TABLE_ROWS"}"
HTML_OUTPUT="${HTML_OUTPUT//@@APPROVED_SUM@@/"$APPROVED_SUM"}"
HTML_OUTPUT="${HTML_OUTPUT//@@MISSING_RECEIPTS_HTML@@/"$MISSING_RECEIPTS_HTML"}"
HTML_OUTPUT="${HTML_OUTPUT//@@CHECK_COUNT@@/"$EVIDENCE_NONE_COUNT"}"

# ---- app/index.html 작성 ----
echo "$HTML_OUTPUT" > app/index.html

# ---- 5. 세 줄 이내 요약 출력 ----
# 상태, 청구액, 확인할 건, 빠진 영수증, 만든 시각

echo ""
echo "=== 식대 청구서 빌드 결과 ==="
echo ""

# 상태 출력
echo "상태: ${STATUS}"

# 청구액 출력
echo "청구액: ${CLAIM_AMOUNT_STR}원"

# 이미지 수 출력
echo "이미지: ${IMAGES_READ}장"

# 확인할 건 / 빠진 영수증 (셋 합쳐서 한 줄 또는 두 줄)
# 결제 내역이 없으면 상태가 아니라 목록이 있는지로 나눠요
CHECK_MSG=""
if [ "$LIST_FILE_COUNT" -eq 0 ]; then
  CHECK_MSG="결제 내역이 없어 빠진 영수증은 확인하지 않음"
elif [ "$EVIDENCE_NONE_COUNT" -gt 0 ]; then
  CHECK_MSG="확인할 건: 증빙 없음 ${EVIDENCE_NONE_COUNT}건, 영수증 ${EVIDENCE_NONE_COUNT}장 누락"
else
  CHECK_MSG="확인할 건: 0건"
fi
echo "$CHECK_MSG"

# 만든 시각
echo "만든 시각: ${CREATED_AT}"

echo ""
echo "청구서: app/index.html"
echo "작업 기록: work/result.csv"
