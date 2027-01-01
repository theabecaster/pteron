#!/bin/zsh
# Ships this checkout to TestFlight: copies it to the build Mac, archives and uploads there, waits
# for App Store Connect to process the build, sets its "What to Test" text, submits it to Beta App
# Review and adds it to the testers' group. It doesn't wait for the approval: TestFlight gives the
# build to the group by itself then. When Apple still reviews an earlier build of the version, it
# says so and exits 0: a later run submits the newest build. See docs/release.md, TestFlight.
#
# Usage: scripts/testflight.sh <notes-file> [--build N] [--skip-upload | --newest] [--dry-run]
#   notes-file     what is new in the version, a line each, read once at the start. The build's "What to
#                  Test" text is the lines that no earlier build in the testers' group had (at most
#                  4000 characters)
#   --build N      the build number (default: date +%y%m%d%H%M); higher than the last upload
#   --skip-upload  don't sync or archive: carry on with build N, already uploaded (needs --build)
#   --newest       like --skip-upload, with the newest uploaded build of project.yml's version; notes
#                  the build already has stay as they are
#   --dry-run      print the steps and check the setup with read-only App Store Connect calls;
#                  nothing is copied, built, uploaded or changed
#
# Environment:
#   TESTFLIGHT_APP_ID    the app's App Store Connect id
#   TESTFLIGHT_GROUP_ID  the beta group the build is added to
#   PTERON_BUILD_HOST    the build Mac's ssh host (as for scripts/sync-macdesk.sh)
#   ASC_ENV              the file that sets ASC_ISS (default: .asc.env in the main checkout)
APP_ID=${TESTFLIGHT_APP_ID:-6835558559}
GROUP_ID=${TESTFLIGHT_GROUP_ID:-8d106899-b4af-4db5-8f75-57aa55db263f}
HOST=${PTERON_BUILD_HOST:-${REXDUO_BUILD_HOST:-macdesk}}

# zsh reads a script as it runs it, so an edit to this file during a run (a pull, a branch switch)
# would change the run. It runs from a copy instead, made before anything else is read.
if [[ -z ${_TESTFLIGHT_REPO:-} ]]; then
  _copy=$(mktemp "${TMPDIR:-/tmp}/testflight.XXXXXX") || exit 1
  cp "${0:A}" "$_copy" || { rm -f "$_copy"; exit 1; }
  _TESTFLIGHT_REPO=${0:A:h:h} _TESTFLIGHT_COPY=$_copy exec /bin/zsh "$_copy" "$@"
fi
REPO=$_TESTFLIGHT_REPO
# zsh holds the copy open while it reads it, so it goes now and no exit or signal can leave it.
rm -f "$_TESTFLIGHT_COPY"
unset _TESTFLIGHT_REPO _TESTFLIGHT_COPY
set -u -o pipefail

usage() {
  echo "usage: scripts/testflight.sh <notes-file> [--build N] [--skip-upload | --newest] [--dry-run]" >&2
  exit 2
}
die() { echo "testflight.sh: $*" >&2; exit 1; }
say() { print -r -- "$(date +%H:%M:%S) $*"; }

NOTES_FILE="" BUILD="" SKIP_UPLOAD=0 NEWEST=0 DRY=0
while (( $# )); do
  case $1 in
    --build) (( $# >= 2 )) || usage; BUILD=$2; shift 2 ;;
    --skip-upload) SKIP_UPLOAD=1; shift ;;
    --newest) NEWEST=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -*) usage ;;
    *) [[ -z $NOTES_FILE ]] || usage; NOTES_FILE=$1; shift ;;
  esac
done
[[ -n $NOTES_FILE ]] || usage
(( NEWEST )) && [[ -n $BUILD ]] && die "--newest finds the build number itself; leave out --build"
(( NEWEST )) && SKIP_UPLOAD=1
(( SKIP_UPLOAD && ! NEWEST )) && [[ -z $BUILD ]] && die "--skip-upload needs --build with the uploaded build number"
BUILD=${BUILD:-$(date +%y%m%d%H%M)}
[[ $BUILD =~ '^[0-9]+(\.[0-9]+){0,2}$' ]] || die "build number '$BUILD' is not like 42 or 1.2.3"

# The notes are read here, once: the file can change afterwards without changing this release.
[[ -f $NOTES_FILE ]] || die "no notes file at $NOTES_FILE"
NOTES=$(<$NOTES_FILE)
[[ -n ${NOTES//[[:space:]]/} ]] || die "$NOTES_FILE is empty"

cd "$REPO" || exit 1
command -v node >/dev/null || die "node is needed for scripts/asc.mjs"
# .asc.env sits at the top of the main checkout; a worktree finds it through the shared repository.
# Its values are exported for asc.mjs and never printed.
MAIN_CHECKOUT="$(cd "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd || echo "$REPO")"
ASC_ENV=${ASC_ENV:-$MAIN_CHECKOUT/.asc.env}
[[ -e $ASC_ENV ]] || die "no $ASC_ENV (it sets ASC_ISS for scripts/asc.mjs)"
set -a; source "$ASC_ENV" >/dev/null; set +a
[[ -n ${ASC_ISS:-} ]] || die "$ASC_ENV does not set ASC_ISS"

# asc METHOD PATH [BODY]: prints the response body, and fails with the status and Apple's error
# text unless the status is 2xx; the body is printed then too, for a caller that tells errors apart.
# asc.mjs prints the status on its first line.
asc() {
  local out code body
  out=$(node scripts/asc.mjs "$@") || { echo "testflight.sh: $1 $2 did not complete" >&2; return 1; }
  code=${out%%$'\n'*}
  [[ $out == *$'\n'* ]] && body=${out#*$'\n'} || body=""
  if [[ $code != 2?? ]]; then
    echo "testflight.sh: $1 $2 answered $code: $(print -r -- "$body" | json 'd.errors?.map(e=>(e.code||"")+" "+(e.detail||e.title)).join("; ")' 2>/dev/null)" >&2
    print -r -- "$body"
    return 1
  fi
  print -r -- "$body"
}
# json EXPR: reads JSON on stdin and prints EXPR of it (`d` is the parsed value); empty for null.
json() {
  node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const d=JSON.parse(s);const v=new Function("d","return ("+process.argv[1]+")")(d);console.log(v??"")})' "$1"
}
# The build's id and processing state, "<id> <state>", or nothing while App Store Connect has no
# such build yet. Another version may have a build with the same number, so it is looked up by both,
# and by its id once that is known.
build_state() {
  if [[ -n $ID ]]; then
    asc GET "/v1/builds/$ID?fields[builds]=processingState" | json 'd.data.id+" "+d.data.attributes.processingState'
  else
    asc GET "/v1/builds?filter[app]=$APP_ID&filter[preReleaseVersion.version]=$VERSION&filter[version]=$BUILD&fields[builds]=processingState&limit=1" \
      | json 'd.data[0] ? d.data[0].id+" "+d.data[0].attributes.processingState : ""'
  fi
}
# The build's Beta App Review state, or nothing when it has not been submitted (Apple answers 200
# with no data then, so an error is a real one).
review_state() {
  asc GET "/v1/builds/$1/betaAppReviewSubmission?fields[betaAppReviewSubmissions]=betaReviewState" \
    | json 'd.data?.attributes?.betaReviewState'
}
# Whether the build is in the testers' group: its number, or nothing.
in_group() {
  asc GET "/v1/builds?filter[app]=$APP_ID&filter[id]=$1&filter[betaGroups]=$GROUP_ID&fields[builds]=version" \
    | json 'd.data[0]?.attributes.version'
}

# The lines of the notes that testers have not been told yet: those that no other build in their group
# has. A build that never reached the group told them nothing, so its lines come again with the next
# one. Build $1 itself doesn't count, for a run that is repeated.
new_notes() {
  asc GET "/v1/builds?filter[app]=$APP_ID&filter[betaGroups]=$GROUP_ID&sort=-uploadedDate&limit=200&fields[builds]=betaBuildLocalizations&include=betaBuildLocalizations&fields[betaBuildLocalizations]=whatsNew" \
    | NOTES=$NOTES SELF=${1:-} node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{
      const d=JSON.parse(s), lines=t=>(t??"").split("\n").map(l=>l.trim()).filter(Boolean);
      const own=new Set(d.data.filter(b=>b.id===process.env.SELF).flatMap(b=>(b.relationships?.betaBuildLocalizations?.data??[]).map(l=>l.id)));
      const told=new Set((d.included??[]).filter(l=>l.type==="betaBuildLocalizations"&&!own.has(l.id)).flatMap(l=>lines(l.attributes.whatsNew)));
      console.log(lines(process.env.NOTES).filter(l=>!told.has(l)).join("\n")||"- Small fixes and improvements.")})'
}

VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\([0-9.]*\)".*/\1/p' project.yml)
[[ -n $VERSION ]] || die "no MARKETING_VERSION in project.yml"
ID=""
if (( NEWEST )); then
  R=$(asc GET "/v1/builds?filter[app]=$APP_ID&filter[preReleaseVersion.version]=$VERSION&filter[expired]=false&sort=-uploadedDate&limit=1&fields[builds]=version" \
    | json 'd.data[0] ? d.data[0].id+" "+d.data[0].attributes.version : ""') || die "could not look up the newest build of $VERSION"
  [[ -n $R ]] || die "App Store Connect has no build of $VERSION"
  ID=${R%% *} BUILD=${R#* }
fi

SHIP="sudo launchctl asuser \$(id -u) sudo -u \$USER zsh -lc '~/rexduo-build/scripts/ship-macdesk.sh $BUILD'"

if (( DRY )); then
  say "dry run: build $BUILD of $(git rev-parse --abbrev-ref HEAD) $(git rev-parse --short HEAD), app $APP_ID, group $GROUP_ID"
  [[ -z $(git status --porcelain) ]] || say "note: the tree has uncommitted changes, and the copy takes them"
  APP=$(asc GET "/v1/apps/$APP_ID?fields[apps]=bundleId,name" | json 'd.data.attributes.name+" ("+d.data.attributes.bundleId+")"') \
    || die "App Store Connect has no app $APP_ID for this key"
  say "app: $APP"
  GROUP=$(asc GET "/v1/betaGroups/$GROUP_ID?fields[betaGroups]=name" | json 'd.data.attributes.name') \
    || die "App Store Connect has no beta group $GROUP_ID"
  say "group: $GROUP"
  EXISTING=$(build_state) || die "could not look up build $BUILD"
  if (( SKIP_UPLOAD )); then
    [[ -n $EXISTING ]] || die "--skip-upload, but App Store Connect has no build $BUILD"
    LOCALES=$(asc GET "/v1/builds/${EXISTING%% *}/betaBuildLocalizations?fields[betaBuildLocalizations]=locale" \
      | json 'd.data.map(x=>x.attributes.locale).join(" ")')
    say "build $BUILD: ${EXISTING#* }, review: $(review_state ${EXISTING%% *}), localizations: ${LOCALES:-none}"
  else
    [[ -z $EXISTING ]] || die "App Store Connect already has build $BUILD; pick a higher number"
    say "would run: scripts/sync-macdesk.sh"
    say "would run: ssh $HOST \"$SHIP\""
  fi
  say "would poll build $BUILD every 30 s until VALID (up to 45 min)"
  NOTES=$(new_notes "${EXISTING%% *}") || die "could not read the earlier builds' notes"
  say "would set whatsNew (${#NOTES} of 4000 characters)$( (( NEWEST )) && echo ' where the build has none'):"
  print -r -- "$NOTES"
  say "would submit for Beta App Review, or stop there if Apple still reviews an earlier build"
  say "would add the build to group $GROUP_ID (5 tries, 30 s apart)"
  exit 0
fi

say "build $BUILD of $(git rev-parse --abbrev-ref HEAD) $(git rev-parse --short HEAD)"
if (( ! SKIP_UPLOAD )); then
  [[ -z $(build_state) ]] || die "App Store Connect already has build $BUILD; pick a higher number"
  say "copying the tree to $HOST"
  scripts/sync-macdesk.sh || die "scripts/sync-macdesk.sh failed"
  say "archiving and uploading on $HOST (log: ~/rexduo-build/build/ship.log there)"
  if ! ssh "$HOST" "$SHIP"; then
    ssh "$HOST" 'tail -5 ~/rexduo-build/build/ship.log' >&2
    die "ship-macdesk.sh failed on $HOST"
  fi
fi

for i in {1..90}; do
  R=$(build_state) || R=""
  ST=${R#* }
  [[ -n $R ]] && ID=${R%% *}
  say "processing $i: ${ST:-not there yet}"
  [[ $ST == VALID ]] && break
  [[ $ST == (INVALID|FAILED) ]] && die "build $BUILD is $ST in App Store Connect"
  sleep 30
done
[[ -n $ID && $ST == VALID ]] || die "build $BUILD did not become VALID in 45 minutes"

# Each build has one localization per test language; App Store Connect usually makes en-US. The
# newest build may come from an older commit than the notes file, so notes it has are its own.
LOCS=$(asc GET "/v1/builds/$ID/betaBuildLocalizations?fields[betaBuildLocalizations]=whatsNew" \
  | json 'd.data.map(x=>x.id+(x.attributes.whatsNew?.trim() ? ":has" : ":none")).join(" ")') || die "could not read the build's localizations"
NOTES=$(new_notes "$ID") || die "could not read the earlier builds' notes"
(( ${#NOTES} <= 4000 )) || die "the build's notes have ${#NOTES} characters; App Store Connect takes 4000"
NOTES_JSON=$(print -r -- "$NOTES" | node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>console.log(JSON.stringify(s.replace(/\n$/,""))))')
if [[ -z $LOCS ]]; then
  asc POST /v1/betaBuildLocalizations "{\"data\":{\"type\":\"betaBuildLocalizations\",\"attributes\":{\"locale\":\"en-US\",\"whatsNew\":$NOTES_JSON},\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"$ID\"}}}}}" >/dev/null \
    || die "could not set the notes"
else
  for LOC in ${=LOCS}; do
    (( NEWEST )) && [[ $LOC == *:has ]] && continue
    LOC=${LOC%:*}
    asc PATCH "/v1/betaBuildLocalizations/$LOC" "{\"data\":{\"type\":\"betaBuildLocalizations\",\"id\":\"$LOC\",\"attributes\":{\"whatsNew\":$NOTES_JSON}}}" >/dev/null \
      || die "could not set the notes"
  done
fi
say "the build has its notes; new in it:"
print -r -- "$NOTES"

# Off by hand in App Store Connect, the approved build would wait for someone to press Notify Testers.
DETAIL=$(asc GET "/v1/builds/$ID/buildBetaDetail?fields[buildBetaDetails]=autoNotifyEnabled" \
  | json 'd.data.id+" "+d.data.attributes.autoNotifyEnabled') || die "could not read the build's beta details"
if [[ ${DETAIL#* } != true ]]; then
  asc PATCH "/v1/buildBetaDetails/${DETAIL%% *}" "{\"data\":{\"type\":\"buildBetaDetails\",\"id\":\"${DETAIL%% *}\",\"attributes\":{\"autoNotifyEnabled\":true}}}" >/dev/null \
    || die "could not turn on the testers' automatic notification"
fi

# A run with --skip-upload or --newest may find the build already submitted.
RS=$(review_state $ID) || die "could not read the review state of build $BUILD"
[[ $RS == REJECTED ]] && die "Beta App Review rejected build $BUILD"
if [[ -z $RS ]]; then
  if R=$(asc POST /v1/betaAppReviewSubmissions "{\"data\":{\"type\":\"betaAppReviewSubmissions\",\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"$ID\"}}}}}"); then
    say "submitted for Beta App Review"
  elif [[ $(print -r -- "$R" | json 'd.errors.length>0 && d.errors.every(e=>e.code.split(".").pop()==="ANOTHER_BUILD_IN_REVIEW")' 2>/dev/null) == true ]]; then
    # Apple reviews one build of a version at a time. That is no fault, and waiting here could take
    # a day: the next push submits its own, newer build. Only the last push needs the command.
    MSG="Build $BUILD is uploaded but not submitted: Apple still reviews an earlier build of this version. The next push to dev submits its own build. If none follows, run this once that review is over: gh workflow run testflight.yml --ref dev -f submit=true"
    say "$MSG"
    [[ -z ${GITHUB_ACTIONS:-} ]] || print -r -- "::notice title=Not with the testers yet::$MSG"
    [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || print -r -- "$MSG" >> "$GITHUB_STEP_SUMMARY"
    exit 0
  else
    die "could not submit build $BUILD for Beta App Review"
  fi
else
  say "already submitted: $RS"
fi

# A submitted build can join the group before its approval. The group sometimes refuses a build for
# a while.
for i in {1..5}; do
  # From the build's side: the group's side has answered 404 for half an hour for an approved build.
  if [[ -n $(in_group $ID) ]] || asc POST "/v1/builds/$ID/relationships/betaGroups" "{\"data\":[{\"type\":\"betaGroups\",\"id\":\"$GROUP_ID\"}]}" >/dev/null; then
    say "in the testers' group"
    say "done: build $BUILD ($ID); the testers get it once Apple approves it"
    exit 0
  fi
  sleep 30
done
die "could not add build $BUILD to group $GROUP_ID"
