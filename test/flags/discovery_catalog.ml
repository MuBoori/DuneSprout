module B = Flag_bootstrap
type title = Full | Brief
let checked = Result.get_ok
let armed = ref false
let equal a b = if !armed then failwith "inspection called application equality" else a = b
let title = checked (B.variants ~slot:64 ~name:"home.title" ~version:1 ~equal
  ~values:["full",Full;"brief",Brief] ~default:Full ~rollout:(10000,Brief) ())
let toggle = checked (B.boolean ~slot:1 ~name:"home.title" ~version:65535
  ~default:false ~rollout:(0,true) ())
let labels = checked (B.variants ~slot:2 ~name:"label-test" ~version:1 ~equal:Bool.equal
  ~values:["true",true;"false",false] ~default:false ())
let hidden = checked (B.boolean ~slot:4 ~name:"unregistered" ~version:1 ~default:true ())
let catalog = Some (B.catalog [Flag labels; Flag toggle; Flag title])
let () = armed := true
