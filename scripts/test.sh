#!/bin/bash
# The unit tests on a simulator.
#   scripts/test.sh fast <sim-udid> <derived-data> [xcodebuild args]   the quick tier, about 4 minutes of tests
#   scripts/test.sh full <sim-udid> <derived-data> [xcodebuild args]   everything: before a push, and after
#                                                                     any change to the keyboards' editing or typing
# Extra args go to xcodebuild, e.g. -only-testing:ProsperTests/ShareTests.
# The fast tier skips the exhaustive sweeps below: 26 tests that take ~500 s of the ~770 s. It also leaves out
# the keyboard classes in `five` (~50 s more) when nothing changed since origin/main can affect them.
set -euo pipefail
tier=${1:?fast or full}; sim=${2:?simulator udid}; dd=${3:?derived data path}; shift 3
cd "$(dirname "$0")/../app"

slow=(
    TypoRateTests/testProseWithAThumb
    KeyboardToolbarTests/testATapQueuedInAStallReachesNothingInTheNewField
    KeyboardToolbarTests/testAFieldSwitchMidEditReachesNothingInTheNewField
    TypoRateTests/testTheLiftCutsTheTypoRate
    KeyboardToolbarTests/testQAHostsDeleteAll
    KeyboardToolbarTests/testQAHostsTakeTheExtentOnly
    KeyboardToolbarTests/testLineEditsOnALongLineTakeEachCharacterOnce
    TypoRateTests/testRunOnsAndSlipsThroughAutocorrect
    SentenceTypoTests/testSentencesThroughAutocorrect
    TerminalKeyboardTests/testHostedKeyboardFollowsItsHeight
    SessionVerbTests/testLongWaitStillReturnsTheReply
    KeyboardToolbarTests/testATapQueuedInAStallReachesNothingAfterTheEditsOwnStepsThere
    KeyboardToolbarTests/testDeleteAllEmptiesALongTextOnARealHost
    KeyboardToolbarTests/testAPressBehindDeleteAllGoesOnceTheFieldIsEmpty
    KeyboardToolbarTests/testAFieldSwitchMidKeptEditOnASlowHostReachesNothingInTheNewField
    SessionConnectionDeliveryTests/testASecondRefusalRestartsTheNoticeTimer
    KeyboardToolbarTests/testDeleteAllTakesTheTextAfterTheCaretOnlyOnceAllBeforeWent
    KeyboardToolbarTests/testLineEditsFreeTheToolbarWithinASecondOfTheFieldShowingEmpty
    KeyboardToolbarTests/testAWalkUnderWayStopsAtAFieldSwitch
    SessionConnectionDeliveryTests/testLateHandBackIsClassifiedByThePasteOpenerNotSize
    RotationResizeTests/testRepairAfterRotationStatesTheSizeAndSkipsTheMirror
    KeyboardToolbarTests/testDeleteLineTakesTheLineAndABreak
    ImagePasteTests/testOnceModifierRaisesKeyboardOnlyAfterDoubleTapWindow
    RotationResizeTests/testSnapshotWaitsForOutputToGoQuiet
    KeyboardToolbarTests/testDdAndCutLineOnAHostSlowerThanTheirWaitsTakeTheLineOrNothing
    KeyboardToolbarTests/testDdAndCutLineOnARunPastTheWindowTakeItOrLeaveTheCaret
)

five=(KeyboardToolbarTests TypoRateTests SentenceTypoTests TerminalKeyboardTests RotationResizeTests)
# The app files a coverage run of the five executed nothing in, past the app's launch; the two extensions no test loads; and
# the test files, less the five and the two whose helpers they use. Any other file under app/ or scripts/ runs the five.
harmless='^app/((Share|Widgets)/.*|Tests/ProsperTests/[A-Za-z]+Tests\.swift|Sources/(App/(Auth|CameraCapture|Channel|ChannelScreen|ChatScreen|CommandsScreen|CopyView|DictationService|HelpView|InsertView|Intents|LiveStatus|LoginView|NewSessionForm|SessionMeta|SettingsView|Sidekick|SpeechModel|TerminalMath|WakeView|XrayCorpus|XrayLists)|Controls/ControlIntents|Share/(ShareSheet|ShareSuggestions)|Shared/(RobotGlyph|SessionActivity|SessionsLiveStatus|SessionsSnapshot)|Transport/(DemoTransport|Machine|ProsperTransport))\.swift)$'
used='/(KeyboardToolbar|TypoRate|SentenceTypo|TerminalKeyboard|RotationResize|KeyboardExtension|ShortcutCap)Tests\.swift$'
# True when something changed since origin/main and none of it can affect the five; false on any doubt.
spares_five() {
    local base changed f
    base=$(git -C .. merge-base HEAD refs/remotes/origin/main 2>/dev/null) || return 1
    changed=$(git -C .. -c core.quotePath=false diff --name-only --no-renames "$base" -- &&
        git -C .. -c core.quotePath=false ls-files --others --exclude-standard) || return 1
    [ -n "$changed" ] || return 1
    while IFS= read -r f; do
        case $f in app/*|scripts/*|\"*) [[ $f =~ $harmless && ! $f =~ $used ]] || return 1 ;; esac
    done <<< "$changed"
}

skip=()
if [ "$tier" = fast ]; then
    for t in "${slow[@]}"; do skip+=("-skip-testing:ProsperTests/$t"); done
    case " $* " in
        *" -only-testing"*|*" -skip-testing"*) ;;   # the caller picks
        *) if spares_five; then
               for t in "${five[@]}"; do skip+=("-skip-testing:ProsperTests/$t"); done
               echo "test.sh: left out ${five[*]}: no change since origin/main reaches them. To run them: add -only-testing:ProsperTests/<class>, or use full."
           fi ;;
    esac
fi

exec /usr/bin/xcodebuild test -project Prosper.xcodeproj -scheme Prosper -destination "id=$sim" \
    -derivedDataPath "$dd" -skipPackagePluginValidation -collect-test-diagnostics never \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO ${skip[@]+"${skip[@]}"} "$@"
