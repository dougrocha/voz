set windows-shell := ["sh", "-eu", "-c"]

# Every check this computer can run. It must say "ready" before a change is called ready
check *args:
    ./check.sh {{args}}
