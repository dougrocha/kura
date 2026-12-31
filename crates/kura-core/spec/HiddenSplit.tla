--------------------------- MODULE HiddenSplit ---------------------------
(* X edits, is restored once from a backup, edits on under the same ID and trims
   its log. E took X's edits from before the restore. X's log no longer reaches
   back to them, so E gets X's documents (PullReply::Snapshot) and can't see from
   the logs that X's history split.
   PullSnapshot is merge_snapshot in crates/kura-core/src/sync/session.rs, then
   Library::reassert: E sends on, as edits of its own, the values its rule picks.
   Run with `just spec`. *)
EXTENDS Naturals

\* "missing" is the rule in the code: X's values that the snapshot lacks. "newer"
\* is the old rule: X's values stamped after the snapshot's last edit from X.
CONSTANTS Rule, LastEdit

Imgs == {1, 2}
None == [val |-> 0, st |-> <<0, 0>>]

\* A stamp is <<time, id>>, X is 1 and E is 2. An edit's value is the time it was made.
VARIABLES now, restored, xSeq, xHead, xDoc, eSeq, eHead, eDoc, sent

vars == <<now, restored, xSeq, xHead, xDoc, eSeq, eHead, eDoc, sent>>

Less(a, b) == a[1] < b[1] \/ (a[1] = b[1] /\ a[2] < b[2])
Win(x, y) == IF Less(x.st, y.st) THEN y ELSE x
Merge(d, e) == [i \in Imgs |-> Win(d[i], e[i])]

Backup == [i \in Imgs |-> IF i = 1 THEN [val |-> 1, st |-> <<1, 1>>] ELSE None]
Nothing == [i \in Imgs |-> None]

Init ==
    /\ now = 1 /\ restored = FALSE
    /\ xSeq = 1 /\ xHead = 1 /\ xDoc = Backup
    /\ eSeq = 0 /\ eHead = 0 /\ eDoc = Nothing
    /\ sent = Nothing

Edit(i) ==
    /\ now < LastEdit
    /\ now' = now + 1
    /\ xSeq' = xSeq + 1 /\ xHead' = now + 1
    /\ xDoc' = [xDoc EXCEPT ![i] = [val |-> now + 1, st |-> <<now + 1, 1>>]]
    /\ UNCHANGED <<restored, eSeq, eHead, eDoc, sent>>

Restore ==
    /\ ~restored /\ restored' = TRUE
    /\ xSeq' = 1 /\ xHead' = 1 /\ xDoc' = Backup
    /\ UNCHANGED <<now, eSeq, eHead, eDoc, sent>>

\* With eSeq >= xSeq the heads are compared and a split shows (LogError::Forked, Restored).
PullSnapshot ==
    /\ eSeq < xSeq
    /\ LET FromX(i) == eDoc[i].st[2] = 1
           Picked(i) == /\ FromX(i)
                        /\ IF Rule = "missing" THEN Less(xDoc[i].st, eDoc[i].st) ELSE eDoc[i].st[1] > xHead
           again == [i \in Imgs |-> IF Picked(i) THEN [val |-> eDoc[i].val, st |-> <<eDoc[i].st[1], 2>>] ELSE None]
           resent == [i \in Imgs |-> IF Less(xDoc[i].st, eDoc[i].st) THEN again[i] ELSE None]
       IN /\ eDoc' = Merge(Merge(eDoc, xDoc), resent)
          /\ sent' = Merge(sent, resent)
    /\ eSeq' = xSeq /\ eHead' = xHead
    /\ UNCHANGED <<now, restored, xSeq, xHead, xDoc>>

SendBack ==
    /\ xDoc' = Merge(xDoc, sent)
    /\ UNCHANGED <<now, restored, xSeq, xHead, eSeq, eHead, eDoc, sent>>

Next == (\E i \in Imgs : Edit(i)) \/ Restore \/ PullSnapshot \/ SendBack

Spec == Init /\ [][Next]_vars

Agree == eSeq = xSeq /\ eHead = xHead => Merge(xDoc, sent) = eDoc

SendsOnlyWhatTheSplitHid == ~restored => sent = Nothing
=============================================================================
