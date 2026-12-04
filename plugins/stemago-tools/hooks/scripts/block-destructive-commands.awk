# block-destructive-commands.awk
# Finds recursive rm in a shell command and decides whether every target is
# clearly safe. Called by block-destructive-commands.sh with the command on
# stdin. Prints exactly one word:
#   OK        no recursive rm runs, or every target is inside a safe root
#   ASK       a recursive rm with a target outside, or one the hook cannot resolve
#   FALLBACK  the command could not be parsed (unbalanced quotes ...)
#
# Environment:
#   HOOK_CWD    working directory of the session (from the hook input)
#   HOOK_ROOTS  safe roots, one per line, most specific first
#   HOME        roots equal to HOME are ignored
#
# rm counts only as a command: first word of a simple command, or a word of a
# wrapper (sudo, xargs, find -exec, env ...). Text in quotes or in a here-doc is
# data, unless the command line also runs a shell or interpreter on a string
# (bash -c, sh, eval, ssh, python -c, ...): then rm in data counts too.
# Command substitution $( ) and backticks are code, also inside double quotes.
# Plain awk only (macOS awk), no gawk extensions.

function lc(x) { return tolower(x) }
function base(x,   y) { y = x; sub(/.*\//, "", y); return y }
function isrm(x,   v) { v = lc(x); return v == "rm" || v ~ /\/rm$/ }
function isrecflag(x) { return x == "--recursive" || (x ~ /^-[^-]/ && x ~ /[rR]/) }

# Data is collected as separate pieces (one string, one here-doc body), so the
# words of different arguments never join into a match.
function hasrm(x,   nc, C, k) {
    nc = split(lc(x), C, DSEP)
    for (k = 1; k <= nc; k++)
        if (C[k] ~ /(^|[^a-z0-9_.-])rm[ \t\n]([^;&|\n]*[ \t])?(-[a-z]*r|--recursive)/) return 1
    return 0
}

# Absolute path without trailing "/" or "/."; "" when it holds "..", "//" or "/./".
function normpath(p) {
    if (p !~ /^\// || index(p, "..")) return ""
    while (1) {
        if (p ~ /\/\.$/) p = substr(p, 1, length(p) - 2)
        else if (length(p) > 1 && p ~ /\/$/) p = substr(p, 1, length(p) - 1)
        else break
    }
    if (p == "" || p ~ /\/\// || p ~ /\/\.\//) return ""
    return p
}

# Sets of directories: elements joined by SEP, UNK = unknown.
function union(a, b,   na, nb, UA, UB, p, q, r, found) {
    if (a == UNK || b == UNK) return UNK
    if (a == "") return b
    if (b == "") return a
    na = split(a, UA, SEP); nb = split(b, UB, SEP); r = a
    for (q = 1; q <= nb; q++) {
        found = 0
        for (p = 1; p <= na; p++) if (UA[p] == UB[q]) found = 1
        if (!found) r = r SEP UB[q]
    }
    return r
}

# Path below a safe root, relative to it. Never the root itself, never a
# wildcard at the top, never version-control data, never a whole worktree
# (.claude, .claude/worktrees, .claude/worktrees/<name>).
function restok(rest,   nc, C, k, pre, l) {
    if (rest == "") return 0
    nc = split(rest, C, "/")
    if (C[1] == "" || C[1] ~ /[*?[]/) return 0
    pre = ""
    for (k = 1; k <= nc; k++) {
        l = lc(C[k])
        if (l == ".git") return 0
        if (C[k] ~ /[*?[]/ && (pre == "" || pre == ".claude" || pre == ".claude/worktrees")) return 0
        pre = (pre == "") ? l : pre "/" l
    }
    l = lc(rest)
    if (l == ".claude" || l == ".claude/worktrees" || l ~ /^\.claude\/worktrees\/[^\/]+$/) return 0
    return 1
}

# The first root the path lies below decides.
function safe(p,   k, r) {
    if (p == "") return 0
    for (k = 1; k <= nroots; k++) {
        r = ROOT[k]
        if (index(p, r "/") == 1) return restok(substr(p, length(r) + 2))
    }
    return 0
}

function tsafe(v, bad, cs,   t, fc, nc, CS, q) {
    if (bad) return 0
    if (v ~ /[~{}]/ || index(v, "..")) return 0
    if (v ~ /^\//) return safe(normpath(v))
    if (cs == UNK || cs == "") return 0
    t = v; sub(/^\.\//, "", t)
    fc = t; sub(/\/.*/, "", fc)
    if (fc == "" || fc == "." || fc ~ /[*?[]/) return 0
    nc = split(cs, CS, SEP)
    for (q = 1; q <= nc; q++) if (!safe(normpath(CS[q] "/" t))) return 0
    return 1
}

# Interpreter that runs code from an argument or from stdin.
function interp_eval(k, m,   q, v) {
    for (q = k + 1; q <= m; q++) {
        v = A[q]
        if (v == "-" || v == "--eval" || v ~ /^-[A-Za-z]*[ceEr]$/) return 1
        if (v !~ /^-/) return 0
    }
    return 1
}

# Target of a cd: an absolute literal path, else unknown.
function cdtarget(f, m,   k, v, p) {
    k = f + 1
    while (k <= m && A[k] ~ /^-[LPe@]+$/) k++
    if (k > m) return UNK
    v = A[k]
    if (AB[k] || v !~ /^\// || v ~ /[~{}*?[]/) return UNK
    p = normpath(v)
    return (p == "") ? UNK : p
}

function rmcheck(from, m, cs,   k, v, rec, nt, TG, eo) {
    rec = 0; nt = 0; eo = 0
    for (k = from; k <= m; k++) {
        v = A[k]
        if (!eo && v == "--") { eo = 1; continue }
        if (!eo && v ~ /^--/) { if (lc(v) == "--recursive") rec = 1; continue }
        if (!eo && v ~ /^-./) { if (v ~ /[rR]/) rec = 1; continue }
        TG[++nt] = k
    }
    if (!rec) return
    if (nt == 0) { ask = 1; return }
    for (k = 1; k <= nt; k++) if (!tsafe(A[TG[k]], AB[TG[k]], cs)) { ask = 1; return }
}

# One simple command at code level L has ended with operator op.
function proc(op,   m, k, q, f, cmd0, bk, cdword, nv) {
    m = nw[L]
    for (k = 1; k <= m; k++) { A[k] = W[L, k]; AB[k] = WB[L, k] }
    nw[L] = 0
    f = 1
    while (f <= m && (A[f] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || (A[f] in RESERVED))) f++
    if (f > m) return
    cmd0 = lc(A[f])

    if (cmd0 == "eval" || cmd0 == "source" || cmd0 == ".") eval_present = 1
    for (k = f; k <= m; k++) {
        bk = base(lc(A[k]))
        if (bk in SHELLS) eval_present = 1
        else if (bk ~ INTERP && interp_eval(k, m)) eval_present = 1
    }

    cdword = (cmd0 == "eval" || cmd0 == "source" || cmd0 == ".")
    for (k = f; k <= m; k++) {
        bk = lc(A[k])
        if ((bk == "cd" && k > f) || bk == "pushd" || bk == "popd") cdword = 1
    }

    if (cmd0 != "git") {
        if (isrm(A[f])) rmcheck(f + 1, m, nestedcd ? UNK : cur)
        else
            for (k = f + 1; k <= m; k++)
                if (isrm(A[k]))
                    for (q = k + 1; q <= m; q++) if (isrecflag(A[q])) ask = 1
    }

    if (L > 1) {
        if (cmd0 == "cd" || cdword) nestedcd = 1
        return
    }
    # Directory for the commands that follow. "cd X && ..." runs the rest of
    # the chain in X; after ";", a newline or "||" it may be X or where the
    # chain started, so both have to be safe.
    if (cmd0 == "cd") {
        nv = cdtarget(f, m)
        if (prevop[1] == "|" || prevop[1] == "||" || op == "|" || op == "||" || op == "&") cur = UNK
        else if (op == "&&") { chain = union(chain, cur); cur = nv }
        else { cur = union(union(chain, cur), nv); chain = "" }
    } else if (cdword) {
        cur = UNK
    } else if (op != "&&" && op != "|") {
        cur = union(chain, cur); chain = ""
    }
}

function resetword() { w[L] = ""; ws[L] = 0; wbad[L] = 0 }
function addc(ch) { w[L] = w[L] ch; ws[L] = 1 }

function endword() {
    if (!ws[L]) return
    if (redir[L]) redir[L] = 0
    else if (hstr[L]) { hstr[L] = 0; data = data DSEP w[L] }
    else {
        nw[L]++
        W[L, nw[L]] = w[L]; WB[L, nw[L]] = wbad[L]
        # Only a word with blanks in it (a quoted string) can hold a command.
        if (w[L] ~ /[ \t\n]/) data = data DSEP w[L]
    }
    resetword()
}

# Before a redirection: a bare number in front of it is the file descriptor.
function fdword() {
    if (ws[L] && !wbad[L] && w[L] ~ /^[0-9]+$/) resetword()
    else endword()
}

function endcmd(op) {
    endword()
    if (nw[L] > 0) { proc(op); prevop[L] = op }
    else if (op != "\n") prevop[L] = op
}

function push(t) {
    st[++sp] = t
    if (t != "D") { L++; nw[L] = 0; resetword(); redir[L] = 0; hstr[L] = 0; prevop[L] = "" }
}
function pop() { if (st[sp] != "D") L--; sp-- }

function readheredocs(pos,   k, j, line, cmp, body) {
    for (k = 1; k <= hq; k++) {
        body = ""
        while (pos <= n) {
            j = index(substr(s, pos), "\n")
            if (j == 0) { line = substr(s, pos); pos = n + 1 }
            else { line = substr(s, pos, j - 1); pos = pos + j }
            cmp = line
            if (HS[k]) sub(/^\t+/, "", cmp)
            if (cmp == HD[k]) break
            body = body line "\n"
        }
        data = data DSEP body
        # An unquoted delimiter expands $( ) and backticks in the body.
        if (!HQ[k] && (index(body, "$(") || index(body, "`"))) exe = exe DSEP body
    }
    hq = 0
    return pos
}

BEGIN {
    UNK = "\001"; SEP = "\034"; DSEP = "\035"; Q = "\047"
    split("! { } if then else elif do while until time", RW, " ")
    for (k in RW) RESERVED[RW[k]] = 1
    split("bash sh zsh dash ksh mksh fish csh tcsh eval su ssh parallel watch script awk gawk nawk mawk", SW, " ")
    for (k in SW) SHELLS[SW[k]] = 1
    INTERP = "^(python[0-9.]*|pypy[0-9.]*|perl[0-9.]*|ruby|node|nodejs|php[0-9.]*|deno|bun|osascript|lua[0-9.]*|tclsh|rscript|pwsh|powershell)$"

    home = ENVIRON["HOME"]; sub(/\/$/, "", home)
    nr = split(ENVIRON["HOOK_ROOTS"], RR, "\n")
    nroots = 0
    for (k = 1; k <= nr; k++) {
        r = RR[k]; sub(/\/+$/, "", r)
        if (r == "" || r == home || r !~ /^\//) continue
        ROOT[++nroots] = r
    }

    cur = normpath(ENVIRON["HOOK_CWD"])
    if (cur == "") cur = UNK
    chain = ""

    s = ""; first = 1
    while ((getline line) > 0) { s = (first ? line : s "\n" line); first = 0 }
    n = length(s)

    ask = 0; eval_present = 0; data = ""; exe = ""; perr = 0; nestedcd = 0; hq = 0
    sp = 0; L = 0; push("C")

    i = 1
    while (i <= n) {
        c = substr(s, i, 1); top = st[sp]; nx = substr(s, i + 1, 1)

        if (top == "D") {
            if (c == "\"") { pop(); i++; continue }
            if (c == "\\") { wbad[L] = 1; if (nx != "\n") addc(nx); i += 2; continue }
            if (c == "`") { wbad[L] = 1; push("B"); i++; continue }
            if (c == "$" && nx == "(") { wbad[L] = 1; push("C"); i += 2; continue }
            if (c == "$") wbad[L] = 1
            addc(c); i++; continue
        }

        if (c == Q) {
            j = index(substr(s, i + 1), Q)
            if (j == 0) { perr = 1; break }
            w[L] = w[L] substr(s, i + 1, j - 1); ws[L] = 1
            i += j + 1; continue
        }
        if (c == "\"") { ws[L] = 1; push("D"); i++; continue }
        if (c == "\\") {
            if (nx == "\n") { i += 2; continue }
            wbad[L] = 1; addc(nx); i += 2; continue
        }
        if (c == "$" && nx == Q) {
            # ANSI-C quoting $'...': skip to the closing quote.
            j = i + 2
            while (j <= n && substr(s, j, 1) != Q) j += (substr(s, j, 1) == "\\") ? 2 : 1
            if (j > n) { perr = 1; break }
            wbad[L] = 1; addc(substr(s, i, j - i + 1)); i = j + 1; continue
        }
        if (c == "$" && nx == "(") { wbad[L] = 1; ws[L] = 1; push("C"); i += 2; continue }
        if (c == "$") { wbad[L] = 1; addc(c); i++; continue }
        if (c == "`") {
            if (top == "B") { endcmd("eoc"); pop(); i++; continue }
            wbad[L] = 1; ws[L] = 1; push("B"); i++; continue
        }
        if (c == ")") {
            if (top == "C" && sp > 1) { endcmd("eoc"); pop(); i++; continue }
            endcmd(";"); i++; continue
        }
        if (c == "(") { if (ws[L]) wbad[L] = 1; push("C"); i++; continue }
        if (c == "#" && !ws[L]) {
            j = index(substr(s, i), "\n")
            i = (j == 0) ? n + 1 : i + j - 1
            continue
        }
        if (c == " " || c == "\t") { endword(); i++; continue }
        if (c == "\n") {
            endword(); i++
            if (hq > 0) i = readheredocs(i)
            endcmd("\n"); continue
        }
        if (c == ";") { endcmd(";"); i++; continue }
        if (c == "&") {
            if (nx == "&") { endcmd("&&"); i += 2; continue }
            if (nx == ">") { endword(); redir[L] = 1; i += 2; if (substr(s, i, 1) == ">") i++; continue }
            endcmd("&"); i++; continue
        }
        if (c == "|") {
            if (nx == "|") { endcmd("||"); i += 2; continue }
            if (nx == "&") { endcmd("|"); i += 2; continue }
            endcmd("|"); i++; continue
        }
        if (c == ">") {
            if (nx == "(") { endword(); push("C"); i += 2; continue }
            fdword(); i++
            while (substr(s, i, 1) ~ /[>|&]/) i++
            redir[L] = 1; continue
        }
        if (c == "<") {
            if (nx == "(") { endword(); push("C"); i += 2; continue }
            if (nx == "<" && substr(s, i + 2, 1) == "<") { fdword(); hstr[L] = 1; i += 3; continue }
            if (nx == "<") {
                fdword(); i += 2; strip = 0
                if (substr(s, i, 1) == "-") { strip = 1; i++ }
                while (substr(s, i, 1) ~ /[ \t]/) i++
                d = ""; dq = 0
                while (i <= n) {
                    ch = substr(s, i, 1)
                    if (ch ~ /[ \t\n;&|<>()]/) break
                    if (ch == Q || ch == "\"") {
                        j = index(substr(s, i + 1), ch)
                        if (j == 0) { perr = 1; break }
                        d = d substr(s, i + 1, j - 1); dq = 1; i += j + 1; continue
                    }
                    if (ch == "\\") { d = d substr(s, i + 1, 1); dq = 1; i += 2; continue }
                    d = d ch; i++
                }
                if (perr || d == "") { perr = 1; break }
                hq++; HD[hq] = d; HS[hq] = strip; HQ[hq] = dq
                continue
            }
            fdword(); i++
            while (substr(s, i, 1) ~ /[>&]/) i++
            redir[L] = 1; continue
        }
        addc(c); i++
    }

    if (!perr) {
        endcmd("eoc")
        if (sp != 1) perr = 1
    }
    if (perr) { print "FALLBACK"; exit }
    if (ask || (eval_present && hasrm(data)) || hasrm(exe)) { print "ASK"; exit }
    print "OK"
}
