#!/bin/sh
# DepthPro2-B/S CoreML 模型抓取（build phase，preBuildScripts 唯一核准腳本）。
#
# 為何不隨 repo 提交：weight.bin 109,173,888 bytes 超過
# GitHub 單檔 100MB 上限，且授權為 Apple Machine Learning
# Research Model License（非商業研究），不進公開散布管道。
# 改為 build 時自 Hugging Face 釘版 revision 下載，
# 逐檔 SHA-256 驗證通過才就位；已就位且雜湊相符即跳過
# （本機重複 build 不重抓）。任一失敗 build 直接紅，
# 不產缺模型的假 IPA。
set -eu

REV="5b0ae69b182a51212404c96c1a9a5b7e627874c4"
BASE="https://huggingface.co/BitesBytesLab/DepthPro2-B-CoreML/resolve/${REV}/depthpro2_b_v3_384x512_lut8_g64.mlpackage"
DEST="${SRCROOT}/Models/DepthPro2B.mlpackage"
CORE="${DEST}/Data/com.apple.CoreML"

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

check() {
  # $1=path $2=expected sha256
  [ -f "$1" ] && [ "$(sha256_of "$1")" = "$2" ]
}

MODEL_SHA="59acae94bbd75824443d7762a6a6659605729f0333deb518c7664dca4a013848"
WEIGHT_SHA="f67737da99ee0da339baf7282340b6ed571950ac87a3776cbdbbeab841a4c977"
MANIFEST_SHA="af46919c5eb3e47590fa0d83ce85d78476d813959d904d9ea853b52835919e18"

# Manifest.json 無 LFS sha256（HF blob oid 為 git sha1），
# 以內容大小 + 關鍵欄位驗證；model/weight 以 SHA-256 把關。
fetch_s() {
  # DepthPro2-S 官方 w4（apple/DepthPro2-coreml 釘版）：
  # model/weight 以 HF LFS SHA-256 把關；Manifest.json
  # 雜湊為釘版 revision 實抓檔的 SHA-256（2026-12-21
  # 實抓驗證），與 B 同級把關。
  S_REV="4e607a682f993bbf95035054fc78ba9ffc81faf2"
  S_BASE="https://huggingface.co/apple/DepthPro2-coreml/resolve/${S_REV}/depthpro2-s_w4.mlpackage"
  S_DEST="${SRCROOT}/Models/DepthPro2S.mlpackage"
  S_CORE="${S_DEST}/Data/com.apple.CoreML"
  S_MODEL_SHA="ebd01de2bc689c93fd51c6d7f3495eb65f1d31e2de8a6c0435eedc5ceee1ea8f"
  S_WEIGHT_SHA="24b741e5608cbdd99bc2b26d4925c410b2d415637c36b1c0b51050af9c9be1db"
  S_MANIFEST_SHA="13f6b10d8e6888a82c235fbe74e02f4c514c63d91c509da0777e2fc310aa69c1"
  if check "${S_CORE}/model.mlmodel" "${S_MODEL_SHA}" \
     && check "${S_CORE}/weights/weight.bin" "${S_WEIGHT_SHA}" \
     && check "${S_DEST}/Manifest.json" "${S_MANIFEST_SHA}"; then
    echo "DepthPro2S model present and hash-verified, skipping download"
    return 0
  fi
  echo "Fetching DepthPro2-S CoreML (pinned ${S_REV})..."
  mkdir -p "${S_CORE}/weights"
  S_TMP="$(mktemp -d)"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${S_TMP}/Manifest.json" "${S_BASE}/Manifest.json"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${S_TMP}/model.mlmodel" \
    "${S_BASE}/Data/com.apple.CoreML/model.mlmodel"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${S_TMP}/weight.bin" \
    "${S_BASE}/Data/com.apple.CoreML/weights/weight.bin"
  check "${S_TMP}/model.mlmodel" "${S_MODEL_SHA}" || {
    echo "error: DepthPro2S model.mlmodel sha256 mismatch" >&2; rm -rf "${S_TMP}"; exit 1; }
  check "${S_TMP}/weight.bin" "${S_WEIGHT_SHA}" || {
    echo "error: DepthPro2S weight.bin sha256 mismatch" >&2; rm -rf "${S_TMP}"; exit 1; }
  check "${S_TMP}/Manifest.json" "${S_MANIFEST_SHA}" || {
    echo "error: DepthPro2S Manifest.json sha256 mismatch" >&2; rm -rf "${S_TMP}"; exit 1; }
  cp "${S_TMP}/Manifest.json" "${S_DEST}/Manifest.json"
  cp "${S_TMP}/model.mlmodel" "${S_CORE}/model.mlmodel"
  cp "${S_TMP}/weight.bin" "${S_CORE}/weights/weight.bin"
  rm -rf "${S_TMP}"
  echo "DepthPro2S model fetched and hash-verified"
}

if check "${CORE}/model.mlmodel" "${MODEL_SHA}" \
   && check "${CORE}/weights/weight.bin" "${WEIGHT_SHA}" \
   && check "${DEST}/Manifest.json" "${MANIFEST_SHA}"; then
  echo "DepthPro2B model present and hash-verified, skipping download"
  fetch_s
  exit 0
fi

echo "Fetching DepthPro2-B CoreML (pinned ${REV})..."
mkdir -p "${CORE}/weights"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${TMP}/Manifest.json" "${BASE}/Manifest.json"
curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${TMP}/model.mlmodel" \
  "${BASE}/Data/com.apple.CoreML/model.mlmodel"
curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "${TMP}/weight.bin" \
  "${BASE}/Data/com.apple.CoreML/weights/weight.bin"

check "${TMP}/model.mlmodel" "${MODEL_SHA}" || {
  echo "error: model.mlmodel sha256 mismatch" >&2; exit 1; }
check "${TMP}/weight.bin" "${WEIGHT_SHA}" || {
  echo "error: weight.bin sha256 mismatch" >&2; exit 1; }
check "${TMP}/Manifest.json" "${MANIFEST_SHA}" || {
  echo "error: Manifest.json sha256 mismatch" >&2; exit 1; }

cp "${TMP}/Manifest.json" "${DEST}/Manifest.json"
cp "${TMP}/model.mlmodel" "${CORE}/model.mlmodel"
cp "${TMP}/weight.bin" "${CORE}/weights/weight.bin"
echo "DepthPro2B model fetched and hash-verified"
fetch_s
