#!/bin/bash
# skill-core 자산(템플릿·프롬프트·스키마·규칙)을 앱 리소스로 복사 (원본: ../stepkeeper).
# 코어 갱신 시 재실행 후 make-golden.py / make-notion-golden.py 재생성.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="${STEPKIPPER_PATH:-../stepkeeper}/src/stepkeeper/skill-core"
for p in generic recipe; do
  mkdir -p "Resources/skill-core/$p"
  cp "$SRC/profiles/$p/template.md" "Resources/skill-core/$p/template.md"
  for lang in ko ja; do
    cp "$SRC/profiles/$p/template.$lang.md" "Resources/skill-core/$p/template.$lang.md"
  done
  cp "$SRC/profiles/$p/prompt.md"   "Resources/skill-core/$p/prompt.md"
  cp "$SRC/profiles/$p/schema.json" "Resources/skill-core/$p/schema.json"
done
mkdir -p "Resources/skill-core/engine"
cp "$SRC/engine/rules.md" "Resources/skill-core/engine/rules.md"
cp "$SRC/engine/highrisk.json" "Resources/skill-core/engine/highrisk.json"
# 템플릿만 브랜딩한다. schema.json은 asset digest(rules+prompt+schema)의 입력이라 한 글자만
# 바뀌어도 코어·확장과 다른 값이 나와 자산 버전별 품질 집계에서 apple만 다른 버킷이 됐다
# (실측: core cd4ee50a0f15 vs apple 3419b4fb916d). 스키마 title은 사용자에게 보이지 않고
# 로드 시 메타 키로 벗겨지므로 브랜딩할 이유가 없다.
python3 scripts/apple_brand.py \
  Resources/skill-core/generic/template*.md \
  Resources/skill-core/recipe/template*.md
echo "synced skill-core assets from $SRC"
