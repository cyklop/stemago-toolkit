# block-destructive-commands.awk
# Reads a shell command like a shell and reports what it really runs. Called by
# block-destructive-commands.sh with the command on stdin. Prints either the
# single line
#   FALLBACK      the command could not be parsed (unbalanced quotes ...)
# or these lines:
#   RM OK|ASK     OK: no recursive rm runs, or every target is inside a safe
#                 root. ASK: a target outside, or one the hook cannot resolve.
#   CODE <text>   the commands on one line, words with blanks (quoted data)
#                 replaced by "_"; when a shell or interpreter runs text, that
#                 text is appended. The text rules of the hook run on this.
#   RESET <dir>   one line per directory a "git reset --hard" runs in; "?" when
#                 the directory is unknown (eval, ssh, wrapper, -C $VAR ...)
#   SQL OK|ASK    DROP DATABASE/TABLE/SCHEMA or TRUNCATE TABLE that a SQL
#                 client or a shell runs. OK: only throwaway names (*_tmp,
#                 *_test, *scratch*) and no remote host. Missing: none runs.
#   SQLDEL        a DELETE FROM ... WHERE 1=1 that a SQL client or shell runs
#   B64           base64-decoded content goes to a shell or interpreter
#
# Environment:
#   HOOK_CWD    working directory of the session (from the hook input)
#   HOOK_ROOTS  safe roots, one per line, most specific first
#   HOME        roots equal to HOME are ignored
#   PGHOST, MYSQL_HOST  a remote default host makes every SQL client remote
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

# Local database host: empty, localhost, loopback or a socket path.
function islocal(h) {
    h = lc(h); gsub(/^\[|\]$/, "", h)
    return h == "" || h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "." || h ~ /^\//
}
function hostbad(h, bad) { return bad || !islocal(h) }

# 1 when a connection URL points to another machine or cannot be read.
function urlremote(u,   h) {
    u = lc(u)
    if (u ~ /^file:/) return 0
    if (u !~ /^[a-z0-9+.-]+:\/\//) return 1
    h = u; sub(/^[^:]*:\/\//, "", h); sub(/[\/?].*$/, "", h); sub(/^.*@/, "", h)
    if (h ~ /^\[/) sub(/\].*$/, "]", h)
    else sub(/:.*$/, "", h)
    return !islocal(h)
}

# Throwaway database or table: some part of a.b is *_tmp, *_test or *scratch*.
function tmpname(x,   nc, C, k) {
    gsub(/[`"\047\[\]]/, "", x)
    if (x == "" || x ~ /[$*?{}]/) return 0
    nc = split(lc(x), C, ".")
    for (k = 1; k <= nc; k++) if (C[k] ~ /_tmp$|_test$|scratch/) return 1
    return 0
}

# DROP / TRUNCATE / DELETE-all statements in a piece of text.
function sqlscan(x,   t, rest, nm, cnt, ok) {
    t = lc(x)
    if (t ~ /(^|[^a-z0-9_])delete[ \t\n]+from[^;]*where[ \t\n]+1[ \t\n]*=[ \t\n]*1/) sqldel = 1
    while (match(t, /(^|[^a-z0-9_])(drop[ \t\n]+(database|table|schema)|truncate[ \t\n]+table)([^a-z0-9_]|$)/)) {
        sqlfound = 1
        rest = substr(t, RSTART + RLENGTH - 1)
        t = substr(t, RSTART + RLENGTH)
        sub(/^[ \t\n]+/, "", rest)
        if (rest ~ /^if[ \t\n]+exists[ \t\n]/) sub(/^if[ \t\n]+exists[ \t\n]+/, "", rest)
        cnt = 0; ok = 1
        while (match(rest, /^[^ \t\n,;()]+/)) {
            nm = substr(rest, 1, RLENGTH); rest = substr(rest, RLENGTH + 1)
            cnt++
            if (!tmpname(nm)) ok = 0
            sub(/^[ \t\n]+/, "", rest)
            if (substr(rest, 1, 1) != ",") break
            rest = substr(rest, 2); sub(/^[ \t\n]+/, "", rest)
        }
        if (cnt == 0 || !ok) sqlbad = 1
    }
}

# Signs of another machine in text that a shell runs (bash -c, ssh ...).
function textremote(x,   t, h) {
    t = lc(x)
    if (t ~ /(^|[^a-z0-9_.-])(ssh|kubectl|oc)[ \t]/) return 1
    while (match(t, /(^|[ \t])(-h|--host|-s)[ \t=]*[^ \t\047";|&)]+/)) {
        h = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
        sub(/^[ \t]*(-h|--host|-s)[ \t=]*/, "", h)
        if (!islocal(h)) return 1
    }
    t = lc(x)
    while (match(t, /[a-z0-9+.-]+:\/\/[^ \t\047";]+/)) {
        h = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
        if (urlremote(h)) return 1
    }
    return 0
}

# SQL clients in one simple command; marks remote hosts.
function sqlcmd(f, m,   k, k2, q, cl, v, lv, h, url, ub, urlset) {
    for (k = f; k <= m; k++) {
        cl = base(lc(A[k]))
        if (cl == "ssh" || cl == "kubectl" || cl == "oc") sqlremote = 1
        if (!(cl in SQLC)) continue
        if (cl == "prisma") {
            if (!(k + 2 <= m && lc(A[k + 1]) == "db" && lc(A[k + 2]) == "execute")) continue
            sqlc = 1; url = ""; ub = 0; urlset = 0
            for (q = k + 3; q <= m; q++) {
                if (A[q] == "--url" && q < m) { url = A[q + 1]; ub = AB[q + 1]; urlset = 1 }
                else if (A[q] ~ /^--url=/) { url = substr(A[q], 7); ub = AB[q]; urlset = 1 }
            }
            # Without --url the target comes from DATABASE_URL: unknown.
            if (!urlset || ub || urlremote(url)) sqlremote = 1
            continue
        }
        sqlc = 1
        for (k2 = 1; k2 < f; k2++) {
            v = A[k2]; lv = lc(v); h = v; sub(/^[^=]*=/, "", h)
            if (lv ~ /^(pghost|mysql_host)=/ && hostbad(h, AB[k2])) sqlremote = 1
            if (lv ~ /^database_url=/ && (AB[k2] || urlremote(h))) sqlremote = 1
        }
        if (cl in FILEDB) continue
        for (q = k + 1; q <= m; q++) {
            v = A[q]
            if (v == "-h" || v == "--host" || (cl == "sqlcmd" && v == "-S")) {
                if (q == m || hostbad(A[q + 1], AB[q + 1])) sqlremote = 1
                q++; continue
            }
            if (v ~ /^--host=/) { if (hostbad(substr(v, 8), AB[q])) sqlremote = 1; continue }
            if (v ~ /^-h[^-]/ || (cl == "sqlcmd" && v ~ /^-S./)) { if (hostbad(substr(v, 3), AB[q])) sqlremote = 1; continue }
            if (v ~ /:\/\//) { if (AB[q] || urlremote(v)) sqlremote = 1; continue }
            lv = lc(v)
            if (lv ~ /(^|[ \t])host=/) {
                h = lv; sub(/^(.*[ \t])?host=/, "", h); sub(/[ \t].*$/, "", h)
                if (hostbad(h, AB[q])) sqlremote = 1
            }
        }
    }
}

# Base64 decoding whose output a shell or interpreter runs: through a pipe
# (base64 -d | sh) or a substitution (bash -c "$(base64 -d ...)", eval $(...),
# sh <(base64 -d ...), $(base64 -d ...) as the command itself).
function b64cmd(f, m, cmd0, op,   k, bk, hb, hd, isdec, xpipe, xsub) {
    hb = 0; hd = 0; xpipe = 0; xsub = 0
    if (cmd0 == "eval" || cmd0 == "source" || cmd0 == ".") { xpipe = 1; xsub = 1 }
    for (k = f; k <= m; k++) {
        bk = base(lc(A[k]))
        if (lc(A[k]) ~ /base64/) hb = 1
        if (A[k] ~ /^-[A-Za-z]*[dD][A-Za-z]*$/ || lc(A[k]) == "--decode") hd = 1
        if (bk in PIPEX) { xpipe = 1; xsub = 1 }
        else if (bk in SHELLS) xsub = 1
        else if (bk ~ INTERP && interp_eval(k, m)) { xpipe = 1; xsub = 1 }
    }
    isdec = hb && hd
    if (prevop[L] != "|") pb64[L] = 0
    if (pb64[L] && xpipe) b64 = 1
    if (cmdsub[L] && (xsub || (A[f] == "" && AB[f]))) b64 = 1
    if (isdec || cmdsub[L]) lvlb64[L] = 1
    pb64[L] = (op == "|") ? (pb64[L] || isdec) : 0
    cmdsub[L] = 0
}

# Text that a shell runs: base64 decoding together with a way to run it.
function textb64(x,   t) {
    t = lc(x)
    if (t !~ /base64([ \t][^|;&\n]*)?[ \t](-d|--decode)([ \t]|$)|b64decode|decodebytes|atob\(/) return 0
    return t ~ /\|[ \t]*(sudo[ \t]+)?([^ \t|;&]*\/)?(sh|bash|zsh|dash|ksh|python[0-9.]*|perl|ruby|node|php)([ \t\n;&|)]|$)|(^|[^a-z0-9_])(eval|exec|system|popen|spawn|execsync)[ \t]*[( \t]|\$\(|`/
}

# git reset --hard: records the directory it runs in.
function gitcmd(f, m, cs,   g, q, r, v, unk, dir, hard, ns, CS, t, p) {
    for (g = f; g <= m; g++) {
        if (base(lc(A[g])) != "git") continue
        unk = 0
        for (q = 1; q < g; q++) {
            v = A[q]
            if (lc(v) ~ /^git_(dir|work_tree)=/) unk = 1
            if (q < f || v ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || v ~ /^-/) continue
            if (!(base(lc(v)) in WRAPOK)) unk = 1
        }
        dir = ""; q = g + 1
        while (q <= m) {
            v = A[q]
            if (v == "-C") {
                if (q == m || AB[q + 1]) { unk = 1; q += 2; continue }
                dir = (dir == "" || A[q + 1] ~ /^\//) ? A[q + 1] : dir "/" A[q + 1]
                q += 2; continue
            }
            if (v == "-c" || v ~ /^--(namespace|exec-path|config-env)$/) { q += 2; continue }
            if (v ~ /^--(git-dir|work-tree)/) { unk = 1; q += (v ~ /=/) ? 1 : 2; continue }
            if (v ~ /^-/) { q++; continue }
            break
        }
        if (q > m || lc(A[q]) != "reset") continue
        hard = 0
        for (r = q + 1; r <= m; r++) if (lc(A[r]) == "--hard") hard = 1
        if (!hard) continue
        if (unk) { RES[++nres] = "?"; continue }
        if (dir ~ /^\//) { p = normpath(dir); RES[++nres] = (p == "") ? "?" : p; continue }
        if (cs == UNK || cs == "") { RES[++nres] = "?"; continue }
        ns = split(cs, CS, SEP)
        for (t = 1; t <= ns; t++) {
            p = (dir == "") ? CS[t] : normpath(CS[t] "/" dir)
            RES[++nres] = (p == "") ? "?" : p
        }
    }
}

# Adds a simple command to the code view.
function codeview(m, op,   k, t) {
    t = ""
    for (k = 1; k <= m; k++) t = t (k > 1 ? " " : "") (A[k] ~ /[ \t\n]/ ? "_" : A[k])
    if (op == "\n" || op == "eoc") op = ";"
    code = code t " " op " "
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

    codeview(m, op)
    sqlcmd(f, m)
    b64cmd(f, m, cmd0, op)
    gitcmd(f, m, nestedcd ? UNK : cur)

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
    if (t != "D") {
        L++; nw[L] = 0; resetword(); redir[L] = 0; hstr[L] = 0; prevop[L] = ""
        pb64[L] = 0; cmdsub[L] = 0; lvlb64[L] = 0
    }
}
# A substitution that decoded base64 marks the command around it.
function pop() {
    if (st[sp] != "D") { if (lvlb64[L]) cmdsub[L - 1] = 1; L-- }
    sp--
}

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
    split("bash sh zsh dash ksh mksh fish csh tcsh ssh su", PW, " ")
    for (k in PW) PIPEX[PW[k]] = 1
    split("sudo env nice nohup time command exec builtin doas", WW, " ")
    for (k in WW) WRAPOK[WW[k]] = 1
    split("mysql mariadb mysqlsh psql pgcli mycli litecli sqlite3 sqlite duckdb sqlcmd clickhouse-client usql prisma", QW, " ")
    for (k in QW) SQLC[QW[k]] = 1
    split("sqlite3 sqlite duckdb litecli", FW, " ")
    for (k in FW) FILEDB[FW[k]] = 1
    envremote = (ENVIRON["PGHOST"] != "" && !islocal(ENVIRON["PGHOST"])) || (ENVIRON["MYSQL_HOST"] != "" && !islocal(ENVIRON["MYSQL_HOST"]))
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
    code = ""; nres = 0; sqlc = 0; sqlremote = 0; sqlfound = 0; sqlbad = 0; sqldel = 0; b64 = 0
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
    print ((ask || (eval_present && hasrm(data)) || hasrm(exe)) ? "RM ASK" : "RM OK")

    # Text that runs: quoted data only when a shell or interpreter runs text.
    run = exe
    if (eval_present) run = data DSEP exe
    nd = split(run, D, DSEP)

    x = code
    for (k = 1; k <= nd; k++) if (D[k] != "") x = x " ; " D[k]
    gsub(/[\n\r]/, " ; ", x)
    print "CODE " x

    for (k = 1; k <= nd; k++)
        if (lc(D[k]) ~ /git[ \t]([^;&|\n]*[ \t])?reset[ \t]([^;&|\n]*[ \t])?--hard/) RES[++nres] = "?"
    for (k = 1; k <= nres; k++) print "RESET " RES[k]

    # SQL counts when a client runs in the line or a shell runs text.
    if (sqlc || nd > 0) {
        nq = split(data DSEP exe, Qp, DSEP)
        for (k = 1; k <= nq; k++) sqlscan(Qp[k])
        sqlscan(code)
        if (sqlfound || sqldel) {
            for (k = 1; k <= nd; k++) if (textremote(D[k])) sqlremote = 1
            if (envremote) sqlremote = 1
        }
    }
    if (sqldel) print "SQLDEL"
    if (sqlfound) print ((sqlbad || sqlremote) ? "SQL ASK" : "SQL OK")

    for (k = 1; k <= nd; k++) if (textb64(D[k])) b64 = 1
    if (b64) print "B64"
}
