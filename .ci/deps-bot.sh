#!/usr/bin/env bash
# Bot de mise à jour quotidienne des dépendances (voir .github/deps-bot.md).
#
#   .ci/deps-bot.sh npm      met à jour app/package-lock.json, écrit results.jsonl
#   .ci/deps-bot.sh report   produit le corps de PR (Markdown) depuis results.jsonl
#
# Variables : MATURITY_DAYS (défaut 3), DEPS_BOT_OUT (défaut $RUNNER_TEMP/deps-bot).
# Toute sortie inattendue d'un outil fait échouer le run : jamais de PR partielle.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
APP="$ROOT/app"
LOCK="$APP/package-lock.json"
IGNORE_FILE="$ROOT/.github/deps-ignore.txt"
OUT="${DEPS_BOT_OUT:-${RUNNER_TEMP:-/tmp}/deps-bot}"
RESULTS="$OUT/results.jsonl"
MATURITY_DAYS="${MATURITY_DAYS:-3}"
REGISTRY='https://registry.npmjs.org/'
MAX_ATTEMPTS=3

RE_NAME='^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$'
RE_VERSION='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
RE_ID='^(GHSA(-[23456789cfghjmpqrvwx]{4}){3}|[0-9]+)$'
RE_STATUS='^(updated|fixed|manual|pending)$'
RE_REASON='^(|maturite|contrainte|aucun-correctif|exclu)$'

die() { echo "::error::$*" >&2; exit 1; }

# Compare les deux locks : une ligne JSON par paquet dont l'ensemble des versions change.
# kind = up | down | added | removed | changed (plusieurs copies, maximum identique).
LOCKDIFF_JS='
const fs = require("fs");
const read = (f) => {
  const lock = JSON.parse(fs.readFileSync(f, "utf8"));
  if (lock.lockfileVersion < 2 || !lock.packages) throw new Error("lockfileVersion >= 2 attendu");
  const byName = new Map();
  for (const [path, meta] of Object.entries(lock.packages)) {
    if (path === "") continue;
    const name = path.slice(path.lastIndexOf("node_modules/") + "node_modules/".length);
    if (!byName.has(name)) byName.set(name, new Set());
    byName.get(name).add(meta.version);
  }
  return byName;
};
const parse = (v) => {
  const [core, pre] = v.split("+")[0].split(/-(.*)/s);
  return { nums: core.split(".").map(Number), pre: pre ?? null };
};
const cmp = (a, b) => {
  const x = parse(a), y = parse(b);
  for (let i = 0; i < 3; i++) if (x.nums[i] !== y.nums[i]) return x.nums[i] - y.nums[i];
  if (x.pre === y.pre) return 0;
  if (x.pre === null) return 1;
  if (y.pre === null) return -1;
  return x.pre < y.pre ? -1 : 1;
};
const max = (s) => [...s].sort(cmp).at(-1);
const join = (s) => [...s].sort(cmp).join(" ");
const [before, after] = [read(process.argv[1]), read(process.argv[2])];
for (const name of new Set([...before.keys(), ...after.keys()])) {
  const b = before.get(name), a = after.get(name);
  if (b && a && join(b) === join(a)) continue;
  let kind;
  if (!b) kind = "added";
  else if (!a) kind = "removed";
  else { const c = cmp(max(a), max(b)); kind = c > 0 ? "up" : c < 0 ? "down" : "changed"; }
  console.log(JSON.stringify({ name, kind, before: b ? join(b) : "", after: a ? join(a) : "" }));
}
'

lockdiff() { node -e "$LOCKDIFF_JS" "$1" "$2"; }

# Noms dont une version verrouillée a été publiée après la date limite (lue sur le registre).
# Toute version plus haute serait aussi trop jeune : npm échouerait en « notarget ».
# shellcheck disable=SC2016 # code JavaScript, rien à développer côté shell
YOUNG_JS='
const fs = require("fs");
const [lockFile, cutoff, registry] = process.argv.slice(1);
const lock = JSON.parse(fs.readFileSync(lockFile, "utf8"));
const wanted = new Map();
for (const [path, meta] of Object.entries(lock.packages)) {
  if (path === "" || meta.link) continue;
  const name = path.slice(path.lastIndexOf("node_modules/") + "node_modules/".length);
  if (!wanted.has(name)) wanted.set(name, new Set());
  wanted.get(name).add(meta.version);
}
const limit = Date.parse(cutoff);
const check = async (name) => {
  const res = await fetch(registry + name.replace("/", "%2F"), { signal: AbortSignal.timeout(30000) });
  if (!res.ok) throw new Error(`registre : ${name} -> HTTP ${res.status}`);
  const time = (await res.json()).time ?? {};
  for (const v of wanted.get(name)) {
    if (!time[v]) throw new Error(`registre : date de publication absente pour ${name}@${v}`);
    if (Date.parse(time[v]) > limit) return name;
  }
  return null;
};
(async () => {
  const names = [...wanted.keys()];
  const young = [];
  for (let i = 0; i < names.length; i += 8) {
    young.push(...(await Promise.all(names.slice(i, i + 8).map(check))).filter(Boolean));
  }
  young.sort().forEach((n) => console.log(n));
})().catch((e) => { console.error(e.message); process.exit(1); });
'

# Valide puis écrit une ligne de résultat : c'est ce qui rend le corps de PR sûr.
emit() {
  local id=$1 package=$2 before=$3 after=$4 status=$5 reason=$6 v
  [[ $package =~ $RE_NAME && $package != *..* ]] || die "ligne de résultat invalide (package): $package"
  [[ -z $id || $id =~ $RE_ID ]] || die "ligne de résultat invalide (id): $id"
  [[ $status =~ $RE_STATUS ]] || die "ligne de résultat invalide (status): $status"
  [[ $reason =~ $RE_REASON ]] || die "ligne de résultat invalide (reason): $reason"
  for v in $before $after; do
    [[ $v =~ $RE_VERSION ]] || die "ligne de résultat invalide (version): $v"
  done
  jq -nc --arg id "$id" --arg package "$package" --arg before "$before" --arg after "$after" \
    --arg status "$status" --arg reason "$reason" \
    '{ecosystem: "npm", id: $id, package: $package, before: $before, after: $after, status: $status, reason: $reason}' \
    >>"$RESULTS"
}

# Liste des paquets exclus ; chaque exclusion doit être justifiée par un commentaire.
read_ignores() {
  [[ -f $IGNORE_FILE ]] || return 0
  local line name
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ ^([^[:space:]#]+)[[:space:]]+#[[:space:]]*[^[:space:]] ]] \
      || die "deps-ignore.txt : commentaire obligatoire sur « $line »"
    name=${BASH_REMATCH[1]}
    [[ $name =~ $RE_NAME ]] || die "deps-ignore.txt : nom de paquet invalide « $name »"
    echo "$name"
  done <"$IGNORE_FILE"
}

# Advisories : une ligne TSV « id paquet raison » par advisory.
audit() {
  local json
  json=$(cd "$APP" && npm audit --json --package-lock-only 2>/dev/null) || true
  jq -e '.vulnerabilities | type == "object"' >/dev/null <<<"$json" \
    || die "sortie inattendue de npm audit"
  jq -r '
    .vulnerabilities | to_entries[] | .key as $pkg | .value as $v
    | $v.via[] | objects
    | ((.url // "") | capture("(?<g>GHSA(-[a-z0-9]{4}){3})$").g // (.source | tostring)) as $id
    | [$id, .name,
       (if $v.fixAvailable == false then "aucun-correctif"
        elif ($v.fixAvailable | type) == "object" and $v.fixAvailable.isSemVerMajor then "contrainte"
        else "maturite" end)]
    | @tsv' <<<"$json" | sort -u
}

cmd_npm() {
  command -v jq >/dev/null || die "jq introuvable"
  [[ $MATURITY_DAYS =~ ^[0-9]+$ ]] || die "MATURITY_DAYS invalide : $MATURITY_DAYS"
  mkdir -p "$OUT"
  : >"$RESULTS"

  local work cutoff attempt name before after id package reason
  local -a names
  work=$(mktemp -d)
  trap 'rm -rf "$work"' RETURN
  cp "$LOCK" "$work/lock.before.json"
  cp "$APP/package.json" "$work/package.before.json"
  audit >"$work/audit.before.tsv"

  cutoff=$(node -e 'console.log(new Date(Date.now() - Number(process.argv[1]) * 864e5).toISOString())' "$MATURITY_DAYS")
  echo "Maturité : versions publiées avant $cutoff"

  read_ignores | LC_ALL=C sort -u >"$work/ignored"
  # Valide le format du lock avant toute chose.
  lockdiff "$work/lock.before.json" "$work/lock.before.json" >/dev/null
  node -e "$YOUNG_JS" "$LOCK" "$cutoff" "$REGISTRY" | LC_ALL=C sort -u >"$work/young" \
    || die "lecture des dates de publication impossible"
  if [[ -s $work/young ]]; then
    echo "Versions verrouillées plus jeunes que ${MATURITY_DAYS} j, laissées en place : $(tr '\n' ' ' <"$work/young")"
  fi
  # Liste nommée explicite : tout le lock sauf les exclusions, les versions verrouillées
  # trop jeunes et les rétrogradations vues.
  jq -r '.packages | keys[] | select(. != "") | sub(".*node_modules/"; "")' "$LOCK" \
    | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$work/ignored" \
    | LC_ALL=C comm -23 - "$work/young" >"$work/names"
  : >"$work/pending"

  for ((attempt = 1; ; attempt++)); do
    cp "$work/lock.before.json" "$LOCK"
    [[ -s $work/names ]] || break
    mapfile -t names <"$work/names"
    (cd "$APP" && npm update --before="$cutoff" --package-lock-only \
      --ignore-scripts --no-audit --no-fund "${names[@]}") \
      || die "npm update a échoué"
    lockdiff "$work/lock.before.json" "$LOCK" >"$work/diff.jsonl"
    # Une version installée à la main depuis moins de MATURITY_DAYS redescendrait :
    # on la laisse en place et on la signale « en attente ».
    jq -r 'select(.kind == "down") | .name' "$work/diff.jsonl" >"$work/down"
    [[ -s $work/down ]] || break
    ((attempt < MAX_ATTEMPTS)) || die "rétrogradations persistantes : $(tr '\n' ' ' <"$work/down")"
    cat "$work/down" >>"$work/pending"
    LC_ALL=C comm -23 "$work/names" <(LC_ALL=C sort -u "$work/down") >"$work/names.next"
    mv "$work/names.next" "$work/names"
  done
  [[ -s $work/names ]] || : >"$work/diff.jsonl"

  # Contrôles du résultat.
  cmp -s "$APP/package.json" "$work/package.before.json" || die "package.json a été modifié"
  jq -e --arg r "$REGISTRY" '[.packages[] | .resolved // empty | startswith($r) | not] | any | not' "$LOCK" >/dev/null \
    || die "une entrée resolved ne pointe pas vers $REGISTRY"
  jq -e '[.packages | to_entries[] | select(.key != "" and (.value.link | not) and (.value.integrity | not))] | length == 0' "$LOCK" >/dev/null \
    || die "une entrée du lock n'a pas d'integrity"
  jq -r '.packages[""] | (.dependencies // {}) + (.devDependencies // {}) | keys[]' "$LOCK" \
    | while read -r name; do
        before=$(jq -r --arg p "node_modules/$name" '.packages[$p].version // ""' "$work/lock.before.json")
        after=$(jq -r --arg p "node_modules/$name" '.packages[$p].version // ""' "$LOCK")
        [[ ${before%%.*} == "${after%%.*}" ]] || die "changement de majeure sur $name : $before → $after"
      done

  # Résultats.
  while IFS=$'\t' read -r name _ before after; do
    emit "" "$name" "$before" "$after" updated ""
  done < <(jq -r 'select(.kind != "down") | [.name, .kind, .before, .after] | @tsv' "$work/diff.jsonl")

  while read -r name; do
    before=$(jq -r --arg n "$name" '.packages | to_entries[] | select(.key | endswith("node_modules/" + $n)) | .value.version' "$work/lock.before.json" | sort -u | tr '\n' ' ')
    emit "" "$name" "${before% }" "" pending maturite
  done < <(sort -u "$work/pending")

  audit >"$work/audit.after.tsv"
  while IFS=$'\t' read -r id package reason; do
    awk -F'\t' -v id="$id" '$1 == id { f = 1 } END { exit !f }' "$work/audit.after.tsv" && continue
    emit "$id" "$package" "" "" fixed ""
  done <"$work/audit.before.tsv"
  while IFS=$'\t' read -r id package reason; do
    grep -qxF "$package" "$work/ignored" && reason=exclu
    emit "$id" "$package" "" "" manual "$reason"
  done <"$work/audit.after.tsv"

  echo "$(wc -l <"$RESULTS" | tr -d ' ') ligne(s) dans $RESULTS"
}

cmd_report() {
  [[ -f $RESULTS ]] || die "$RESULTS introuvable : lancer d'abord « deps-bot.sh npm »"
  # Revalide chaque ligne avant de la publier.
  local line
  while IFS= read -r line; do
    jq -e 'keys == ["after","before","ecosystem","id","package","reason","status"]' >/dev/null <<<"$line" \
      || die "ligne de résultat invalide : $line"
  done <"$RESULTS"

  local link='(if .id == "" then "" elif (.id | startswith("GHSA")) then "[\(.id)](https://github.com/advisories/\(.id))" else .id end)'
  echo "Mises à jour npm de \`app/package-lock.json\` dans les plages de \`app/package.json\`,"
  echo "versions publiées depuis au moins ${MATURITY_DAYS} jours."
  echo
  if jq -e -s 'map(select(.status == "updated")) | length > 0' "$RESULTS" >/dev/null; then
    echo "## Paquets mis à jour"
    echo
    echo "| Paquet | Avant | Après |"
    echo "|---|---|---|"
    jq -r 'select(.status == "updated") | "| `\(.package)` | \(if .before == "" then "—" else .before end) | \(if .after == "" then "—" else .after end) |"' "$RESULTS"
    echo
  fi
  if jq -e -s 'map(select(.status == "fixed")) | length > 0' "$RESULTS" >/dev/null; then
    echo "## Failles corrigées"
    echo
    echo "| Advisory | Paquet |"
    echo "|---|---|"
    jq -r "select(.status == \"fixed\") | \"| \(${link}) | \`\(.package)\` |\"" "$RESULTS"
    echo
  fi
  if jq -e -s 'map(select(.status == "manual" or .status == "pending")) | length > 0' "$RESULTS" >/dev/null; then
    echo "## Non corrigé ou en attente"
    echo
    echo "| Paquet | Advisory | Raison |"
    echo "|---|---|---|"
    jq -r "select(.status == \"manual\" or .status == \"pending\") | \"| \`\(.package)\` | \(${link}) | \(.reason) |\"" "$RESULTS"
    echo
    echo "Raisons : *maturite* = correctif publié depuis moins de ${MATURITY_DAYS} jours ;"
    echo "*contrainte* = correctif hors de la plage de \`package.json\` (montée de majeure manuelle) ;"
    echo "*aucun-correctif* = pas de version corrigée publiée ; *exclu* = listé dans \`.github/deps-ignore.txt\`."
    echo
  fi
  echo "_PR générée par \`.ci/deps-bot.sh\` ; elle est recréée à chaque exécution du bot._"
}

case "${1:-}" in
  npm) cmd_npm ;;
  report) cmd_report ;;
  *) die "usage : $0 npm|report" ;;
esac
