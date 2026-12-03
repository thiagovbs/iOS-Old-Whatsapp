# Replace only the Go ARM64 scheduler's user-mode timer loop.
# Preserve toolchains that already implement the function without timer reads.
function emit_function() {
    if (body ~ /MRS[[:space:]]+CNTVCT_EL0/) {
        print "TEXT runtime·procyieldAsm(SB),NOSPLIT,$0-0"
        print "\tMOVWU\tcycles+0(FP), R0"
        print "\tCBZ\tR0, ios12_done"
        print "ios12_spin:"
        print "\tSUB\t$1, R0, R0"
        print "\tCBNZ\tR0, ios12_spin"
        print "ios12_done:"
        print "\tRET"
        print ""
    } else {
        printf "%s", body
    }
    inside = 0
}

/^TEXT runtime·procyieldAsm\(SB\),NOSPLIT,\$0-0$/ {
    inside = 1
    found++
    body = $0 "\n"
    next
}

inside && /^TEXT / { emit_function() }
inside && /^done:$/ { last_label = 1 }
inside && last_label && /^[[:space:]]+RET[[:space:]]*$/ {
    body = body $0 "\n"
    emit_function()
    last_label = 0
    next
}
inside { body = body $0 "\n"; next }
{ print }

END {
    if (inside) {
        emit_function()
    }
    if (found != 1) {
        print "Não foi possível localizar runtime.procyieldAsm no Go." > "/dev/stderr"
        exit 1
    }
}
