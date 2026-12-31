---------------------------- MODULE CopySync ----------------------------
(* Two libraries, A and a copy of its folder B, sharing one replica ID, so an
   edit on each can get the same stamp. Each makes at most one edit.
   A third library holding everything either wrote is the action
   HeldElsewhere, not a library of its own.
   Pull is crates/kura-core/src/sync/session.rs: pull_from, cut_forks, cut_fork
   (cut the fork, queue the cut values, take a new ID via rebirth_above) and
   Library::reassert (re-send the queued values). Which values reassert skips
   is ImageDoc::reassert in crates/kura-core/src/sync/doc.rs, given the writes
   readable_held_writes (session.rs) finds in the log. Run with `just spec`. *)
EXTENDS Naturals, FiniteSets

\* "value" is the rule in the code. "stamp" (before af065b6), "valueOrBase"
\* (af065b6) and "bump" (re-sent values stamped one counter up) are the old rules,
\* kept so the check proves the model still finds the bug they had.
CONSTANTS Rule

Libs == {"A", "B"}
Imgs == {1, 2, 3}
None == [val |-> 0, st |-> <<0, 0, 0>>]

VARIABLES id, nextId, log, doc, last, edited, trimmed, fresh, held, made, now, offline

vars == <<id, nextId, log, doc, last, edited, trimmed, fresh, held, made, now, offline>>

\* Stamps are <<wall, counter, id>>; values break ties, as Lww does.
Less(a, b) == \/ a[1] < b[1]
              \/ a[1] = b[1] /\ a[2] < b[2]
              \/ a[1] = b[1] /\ a[2] = b[2] /\ a[3] < b[3]
Beats(x, y) == Less(y.st, x.st) \/ (x.st = y.st /\ x.val > y.val)
Win(x, y) == IF Beats(x, y) THEN x ELSE y
MergeDocs(d, e) == [i \in Imgs |-> Win(d[i], e[i])]

Before == [o |-> 1, s |-> 1, st |-> <<0, 0, 1>>, img |-> 1, val |-> 1, known |-> TRUE]
Copied == [i \in Imgs |-> IF i = 1 THEN [val |-> 1, st |-> <<0, 0, 1>>] ELSE None]
Empty == [i \in Imgs |-> None]
NoOffline == [img |-> 0, saw |-> 0, st |-> <<0, 0, 0>>]

Init ==
    /\ id = [l \in Libs |-> 1]
    /\ nextId = 2
    /\ log = [l \in Libs |-> {Before}]
    /\ doc = [l \in Libs |-> Copied]
    /\ last = [l \in Libs |-> <<0, 0>>]
    /\ edited = [l \in Libs |-> FALSE]
    /\ trimmed = [l \in Libs |-> FALSE]
    /\ fresh = [p \in Libs \X Libs |-> FALSE]
    /\ held = [l \in Libs |-> FALSE]
    /\ made = {}
    /\ now = 0
    /\ offline = NoOffline

Seqs(L, o) == {op.s : op \in {x \in L : x.o = o}}
MaxSeq(L, o) == IF Seqs(L, o) = {} THEN 0 ELSE CHOOSE n \in Seqs(L, o) : \A m \in Seqs(L, o) : m <= n
Tick(l) == IF now > last[l][1] THEN <<now, 0>> ELSE <<last[l][1], last[l][2] + 1>>
MaxClock(a, b) == IF a[1] > b[1] \/ (a[1] = b[1] /\ a[2] >= b[2]) THEN a ELSE b

Stale(l) == [p \in Libs \X Libs |-> IF p[2] = l /\ p[1] # l THEN FALSE ELSE fresh[p]]

Edit(l, i) ==
    /\ ~edited[l] /\ i # 1
    /\ LET c == Tick(l)
           st == <<c[1], c[2], id[l]>>
           v == IF l = "A" THEN 2 ELSE 3
           op == [o |-> id[l], s |-> MaxSeq(log[l], id[l]) + 1, st |-> st, img |-> i, val |-> v, known |-> TRUE]
       IN /\ log' = [log EXCEPT ![l] = @ \cup {op}]
          /\ doc' = [doc EXCEPT ![l][i] = Win([val |-> v, st |-> st], @)]
          /\ last' = [last EXCEPT ![l] = c]
          /\ made' = made \cup {[img |-> i, val |-> v, st |-> st]}
    /\ edited' = [edited EXCEPT ![l] = TRUE]
    /\ fresh' = Stale(l)
    /\ held' = [held EXCEPT ![l] = FALSE]
    /\ UNCHANGED <<id, nextId, trimmed, now, offline>>

ClockMoves == now = 0 /\ now' = 1 /\ UNCHANGED <<id, nextId, log, doc, last, edited, trimmed, fresh, held, made, offline>>

\* pull_from's log.trim_through with keep_ops = 0, once a peer holds everything.
HeldElsewhere(l) ==
    /\ ~held[l]
    /\ held' = [held EXCEPT ![l] = TRUE]
    /\ UNCHANGED <<id, nextId, log, doc, last, edited, trimmed, fresh, made, now, offline>>

Trim(l) ==
    /\ ~trimmed[l] /\ held[l]
    /\ log' = [log EXCEPT ![l] = {[op EXCEPT !.known = FALSE] : op \in @}]
    /\ trimmed' = [trimmed EXCEPT ![l] = TRUE]
    /\ UNCHANGED <<id, nextId, doc, last, edited, fresh, held, made, now, offline>>

Same(x, y) == x.st = y.st /\ x.img = y.img /\ x.val = y.val
Differs(L, M, o) == \E x \in L, y \in M : x.o = o /\ y.o = o /\ x.s = y.s /\ ~Same(x, y)
FirstDiff(L, M, o) == CHOOSE n \in Seqs(L, o) :
    /\ \E x \in L, y \in M : x.o = o /\ y.o = o /\ x.s = n /\ y.s = n /\ ~Same(x, y)
    /\ \A m \in Seqs(L, o) : m < n => ~\E x \in L, y \in M : x.o = o /\ y.o = o /\ x.s = m /\ y.s = m /\ ~Same(x, y)

\* ImageDoc::reassert's only_the_fork_wrote, with `held` from readable_held_writes.
Skipped(L, d, i, st) ==
    CASE Rule = "stamp" -> \E op \in L : op.st = st
      [] Rule = "valueOrBase" -> \E op \in L : op.st = st /\ (~op.known \/ (op.img = i /\ op.val = d[i].val))
      [] Rule \in {"value", "bump"} -> \E op \in L : op.st = st /\ op.known /\ op.img = i /\ op.val = d[i].val

Pull(l, p) ==
    /\ l # p
    /\ ~\E o \in {x.o : x \in log[l]} \ {id[l]} : Differs(log[l], log[p], o)   \* else LogError::Forked
    /\ LET own == id[l]
           forked == Differs(log[l], log[p], own)
           cut == IF forked THEN {x \in log[l] : x.o = own /\ x.s >= FirstDiff(log[l], log[p], own)} ELSE {}
           keep == log[l] \ cut
           head == MaxSeq(keep, own)
           headSt == IF head = 0 THEN <<0, 0, 0>> ELSE (CHOOSE x \in keep : x.o = own /\ x.s = head).st
           queued == IF forked THEN {i \in Imgs : doc[l][i].st[3] = own /\ (head = 0 \/ Less(headSt, doc[l][i].st))} ELSE {}
           me == IF forked THEN nextId ELSE own
           recv == {x \in log[p] : ~\E y \in keep : y.o = x.o /\ y.s = x.s}
           kept == keep \cup recv
           \* PullReply::Snapshot: a peer that trimmed its history sends its documents.
           snapshot == \E x \in recv : ~x.known
           best(i) == CHOOSE w \in {[val |-> x.val, st |-> x.st] : x \in {y \in recv : y.img = i}} \cup {None} :
                          \A x \in {y \in recv : y.img = i} : ~Beats([val |-> x.val, st |-> x.st], w)
           d1 == IF snapshot THEN MergeDocs(doc[l], doc[p]) ELSE [i \in Imgs |-> Win(doc[l][i], best(i))]
           resend == {i \in queued : doc[l][i].st = d1[i].st /\ ~Skipped(kept, d1, i, d1[i].st)}
           base == MaxSeq(kept, me)
           again(i) == <<d1[i].st[1], d1[i].st[2] + (IF Rule = "bump" THEN 1 ELSE 0), me>>
           order == CHOOSE f \in [resend -> 1..3] : \A a, b \in resend : a < b => f[a] < f[b]
           new == {[o |-> me, s |-> base + order[i], st |-> again(i),
                    img |-> i, val |-> d1[i].val, known |-> TRUE] : i \in resend}
           d2 == [i \in Imgs |-> IF i \in resend THEN [val |-> d1[i].val, st |-> again(i)] ELSE d1[i]]
           changed == kept \cup new # log[l] \/ d2 # doc[l]
       IN /\ log' = [log EXCEPT ![l] = kept \cup new]
          /\ doc' = [doc EXCEPT ![l] = d2]
          /\ id' = [id EXCEPT ![l] = me]
          /\ nextId' = IF forked THEN nextId + 1 ELSE nextId
          /\ last' = [last EXCEPT ![l] = MaxClock(@, last[p])]
          /\ fresh' = [q \in Libs \X Libs |->
                IF q = <<l, p>> THEN TRUE
                ELSE IF changed /\ q[2] = l /\ q[1] # l THEN FALSE ELSE fresh[q]]
          /\ held' = IF changed THEN [held EXCEPT ![l] = FALSE] ELSE held
    /\ UNCHANGED <<edited, trimmed, made, now, offline>>

\* A device with the lowest ID and a slow clock sees a value, goes offline and edits it.
EditOffline(l, i) ==
    /\ offline = NoOffline /\ i # 1 /\ doc[l][i].val # 0
    /\ offline' = [img |-> i, saw |-> doc[l][i].val, st |-> <<doc[l][i].st[1], doc[l][i].st[2] + 1, 0>>]
    /\ UNCHANGED <<id, nextId, log, doc, last, edited, trimmed, fresh, held, made, now>>

Settled == \A l \in Libs : edited[l]

Next == \/ \E l \in Libs, i \in Imgs : Edit(l, i)
        \/ ClockMoves
        \/ \E l \in Libs : HeldElsewhere(l)
        \/ \E l \in Libs : Trim(l)
        \/ \E l, p \in Libs : Pull(l, p)
        \/ \E l \in Libs, i \in Imgs : EditOffline(l, i)

Spec == Init /\ [][Next]_vars

Agree == fresh[<<"A", "B">>] /\ fresh[<<"B", "A">>] => doc["A"] = doc["B"]

NoEditVanishes == fresh[<<"A", "B">>] /\ fresh[<<"B", "A">>] =>
    \A e \in made, l \in {"A", "B"} : ~Beats([val |-> e.val, st |-> e.st], doc[l][e.img])

OfflineEditWins == offline # NoOffline =>
    \A l \in Libs : doc[l][offline.img].val = offline.saw => Less(doc[l][offline.img].st, offline.st)

Bounded == nextId <= 4
=============================================================================
