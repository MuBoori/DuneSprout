type error = Flag_engine.error = Invalid | Unregistered | Pin_mismatch | Corrupt | Full | Audit_full
                               | Conflict | Unavailable | Commit_unknown
type id = Flag_engine.id
type scope = Flag_engine.scope
type 'a flag = 'a Flag_engine.flag
type reader = Flag_engine.reader
val id : string -> (id,error) result
val global : scope
val tenant : id -> scope
val user : tenant:id -> user:id -> scope
val default : 'a flag -> 'a
val resolve : reader -> 'a flag -> scope -> ('a,error) result
