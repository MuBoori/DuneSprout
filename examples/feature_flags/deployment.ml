module F = Framework_flags
module B = Flag_bootstrap
let compact = Result.get_ok (B.boolean ~slot:1 ~name:"compact.layout" ~version:1
  ~default:false ~rollout:(2500,true) ())
let catalog = Result.get_ok (B.catalog [B.Flag compact])
let migration = Flag_postgres.schema catalog
let reader ~pool = Flag_postgres.reader ~pool catalog
let operator ~pool = Flag_postgres.operator ~pool catalog
