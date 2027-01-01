#!/bin/zsh
# Tests scripts/testflight.sh against a stand-in for scripts/asc.mjs: nothing reaches App Store
# Connect, and no key is needed. Usage: scripts/testflight-test.sh
set -u
HERE=${0:A:h}
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/scripts" "$T/bin"
cp "$HERE/testflight.sh" "$T/scripts/"
printf '    MARKETING_VERSION: "9.9.9"\n' > "$T/project.yml"
echo "What is new" > "$T/notes.txt"
echo "ASC_ISS=test" > "$T/env"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/sleep"

# Answers as App Store Connect does, from the state in FAKE_*, and logs every call that writes.
cat > "$T/scripts/asc.mjs" <<'JS'
import fs from 'node:fs';
const [method, path, body] = process.argv.slice(2);
const e = process.env;
const say = (code, body) => { console.log(code); console.log(body ? JSON.stringify(body) : ''); process.exit(0); };
const fail = (code, what) => say(code, { errors: what.split(' ').map(c => ({ code: c, detail: 'stand-in' })) });
if (method !== 'GET') fs.appendFileSync(e.CALLS, `${method} ${path}\n`);
if (body?.includes('whatsNew'))
  fs.writeFileSync(e.CALLS + '.notes', (b => b.data.attributes.whatsNew)(JSON.parse(body)) + '\n');
if (e.FAKE_BROKEN && path.includes(e.FAKE_BROKEN)) fail(500, 'UNEXPECTED_ERROR');
if (path.includes('/betaAppReviewSubmission?'))
  say(200, { data: e.FAKE_REVIEW ? { attributes: { betaReviewState: e.FAKE_REVIEW } } : null });
if (path.includes('/buildBetaDetail?'))
  say(200, { data: { id: 'DETAIL', attributes: { autoNotifyEnabled: e.FAKE_NOTIFY !== 'off' } } });
// The builds the testers have, each with its notes: FAKE_TOLD is "ID=text|ID2=text".
if (path.includes('filter[betaGroups]') && path.includes('include=betaBuildLocalizations')) {
  const told = (e.FAKE_TOLD ?? '').split('|').filter(Boolean).map(t => t.split('='));
  say(200, { data: told.map(([id]) => ({ id, relationships: { betaBuildLocalizations: { data: [{ id: 'L' + id }] } } })),
    included: told.map(([id, t]) => ({ type: 'betaBuildLocalizations', id: 'L' + id, attributes: { whatsNew: t } })) });
}
if (path.includes('filter[betaGroups]'))
  say(200, { data: e.FAKE_IN_GROUP ? [{ id: 'ID', attributes: { version: '42' } }] : [] });
// By number the build is still processing: only a run that goes on with its id sees it valid.
if (path.includes('filter[preReleaseVersion.version]=9.9.9') && path.includes('filter[version]=42'))
  e.FAKE_NEWEST ? fail(400, 'LOOKED_UP_AGAIN') : say(200, { data: [{ id: 'ID', attributes: { processingState: 'PROCESSING' } }] });
if (path.includes('filter[preReleaseVersion.version]=9.9.9'))
  say(200, { data: [{ id: 'ID', attributes: { version: '42' } }] });
if (path.includes('filter[version]=42')) fail(400, 'NUMBER_WITHOUT_VERSION');
if (path.startsWith('/v1/builds/ID?')) say(200, { data: { id: 'ID', attributes: { processingState: e.FAKE_STATE || 'VALID' } } });
if (path.includes('/betaBuildLocalizations?'))
  say(200, { data: (e.FAKE_NOTES ?? 'none').split(',').filter(Boolean).map((n, i) => ({ id: i ? 'LOC' + i : 'LOC', attributes: { whatsNew: n === 'none' ? null : n } })) });
if (method === 'POST' && path === '/v1/betaAppReviewSubmissions')
  e.FAKE_REFUSAL ? fail(422, e.FAKE_REFUSAL) : say(201, { data: {} });
if (method === 'PATCH') say(200, { data: {} });
if (method === 'POST' && path === '/v1/betaBuildLocalizations') say(201, { data: {} });
if (method === 'POST' && path === '/v1/builds/ID/relationships/betaGroups') say(204);
fail(404, 'NOT_FOUND');
JS

NOTES='PATCH /v1/betaBuildLocalizations/LOC'
SUBMIT='POST /v1/betaAppReviewSubmissions'
GROUP='POST /v1/builds/ID/relationships/betaGroups'
FAILED=0
# check NAME EXIT TEXT CALLS [VAR=value …] -- ARGUMENTS: runs the script and compares its exit
# status, the calls that write (joined by "; ") and a text its output must hold.
check() {
  local name=$1 want=$2 text=$3 calls=$4 out rc got; shift 4
  local -a vars; while [[ $1 != -- ]]; do vars+=("$1"); shift; done; shift
  : > "$T/calls"
  out=$(env -u GITHUB_ACTIONS -u GITHUB_STEP_SUMMARY PATH="$T/bin:$PATH" ASC_ENV="$T/env" CALLS="$T/calls" \
    "${vars[@]}" zsh "$T/scripts/testflight.sh" "$T/notes.txt" "$@" 2>&1); rc=$?
  got=${(j:; :)${(f)"$(<"$T/calls")"}}
  if [[ $rc == $want && $got == $calls && $out == *"$text"* ]]; then
    echo "ok: $name"
  else
    FAILED=1
    print -r -- "FAILED: $name: exit $rc (want $want), calls [$got] (want [$calls]), text \"$text\"
$out"
  fi
}
UPLOADED=(--skip-upload --build 42)
BUSY=FAKE_REFUSAL=ENTITY_UNPROCESSABLE.ANOTHER_BUILD_IN_REVIEW

check "submits and joins the group without waiting" 0 "done: build 42" "$NOTES; $SUBMIT; $GROUP" -- $UPLOADED
check "the newest build is found once, by its id" 0 "done: build 42 (ID)" "$NOTES; $SUBMIT; $GROUP" FAKE_NEWEST=1 -- --newest
check "the newest build keeps its notes" 0 "done" "$SUBMIT; $GROUP" FAKE_NOTES="Its own" -- --newest
check "only missing notes are written" 0 "done" "PATCH /v1/betaBuildLocalizations/LOC1; $SUBMIT; $GROUP" \
  FAKE_NOTES="Its own,none" -- --newest
check "a build without a localization gets one" 0 "done" "POST /v1/betaBuildLocalizations; $SUBMIT; $GROUP" \
  FAKE_NOTES= -- --newest
check "a chosen build gets the file's notes" 0 "done" "$NOTES; $SUBMIT; $GROUP" FAKE_NOTES="Old" -- $UPLOADED
check "an earlier review is no failure" 0 "-f submit=true" "$NOTES; $SUBMIT" $BUSY -- $UPLOADED
check "on GitHub it is a notice" 0 "::notice title=" "$NOTES; $SUBMIT" $BUSY GITHUB_ACTIONS=true \
  GITHUB_STEP_SUMMARY="$T/summary" -- $UPLOADED
grep -q "submit=true" "$T/summary" || { echo "FAILED: no text in the run's summary"; FAILED=1; }
check "another refusal fails" 1 "BETA_CONTRACT_MISSING" "$NOTES; $SUBMIT" \
  FAKE_REFUSAL=ENTITY_UNPROCESSABLE.BETA_CONTRACT_MISSING -- $UPLOADED
check "an earlier review with another refusal fails" 1 "BETA_CONTRACT_MISSING" "$NOTES; $SUBMIT" \
  FAKE_REFUSAL="ENTITY_UNPROCESSABLE.ANOTHER_BUILD_IN_REVIEW ENTITY_UNPROCESSABLE.BETA_CONTRACT_MISSING" -- $UPLOADED
check "a waiting build only joins the group" 0 "done" "$NOTES; $GROUP" FAKE_REVIEW=WAITING_FOR_REVIEW -- $UPLOADED
check "a build in the group is left there" 0 "done" "" FAKE_REVIEW=APPROVED FAKE_IN_GROUP=1 FAKE_NOTES="Its own" -- --newest
check "a rejected build fails" 1 "rejected" "$NOTES" FAKE_REVIEW=REJECTED -- $UPLOADED
check "an invalid build fails" 1 "is INVALID" "" FAKE_STATE=INVALID -- $UPLOADED
check "an unreadable review state fails" 1 "review state" "$NOTES" FAKE_BROKEN=/betaAppReviewSubmission\? -- $UPLOADED
check "a group that keeps refusing fails" 1 "could not add" \
  "$NOTES; $SUBMIT; $GROUP; $GROUP; $GROUP; $GROUP; $GROUP" FAKE_BROKEN=relationships/betaGroups -- $UPLOADED
check "the notification is turned on" 0 "done" "$NOTES; PATCH /v1/buildBetaDetails/DETAIL; $SUBMIT; $GROUP" \
  FAKE_NOTIFY=off -- $UPLOADED
# notes NAME TEXT [FAKE_TOLD]: the text a build gets from a file with three lines.
notes() {
  rm -f "$T/calls.notes"
  check "$1" 0 "done" "$NOTES; $SUBMIT; $GROUP" FAKE_TOLD="${3:-}" -- $UPLOADED
  [[ $(<"$T/calls.notes") == "$2" ]] || { FAILED=1; print -r -- "FAILED: $1: the notes were [$(<"$T/calls.notes")]"; }
}
print -l -- "- One" "- Two" "- Three" > "$T/notes.txt"
notes "the first build tells everything" $'- One\n- Two\n- Three'
notes "a build tells only what no earlier one did" "- Three" $'B1=- One|B2=- Two\n- One '
notes "a repeated run tells the same again" $'- Two\n- Three' $'ID=- Two\n- Three|B1=- One'
notes "a build with nothing new says so" "- Small fixes and improvements." $'B1=- One\n- Two\n- Three'
check "unreadable earlier notes fail" 1 "earlier builds' notes" "" FAKE_BROKEN=include=betaBuildLocalizations -- $UPLOADED
check "--newest refuses a build number" 1 "leave out --build" "" -- --newest --build 42
exit $FAILED
