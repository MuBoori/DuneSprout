let map = List.map
let filter = List.filter
let reduce ~init f items = List.fold_left f init items

let group_by (type key) ~compare ~(key : _ -> key) items =
  let module Groups = Map.Make (struct
    type t = key
    let compare = compare
  end) in
  let add (order, groups) item =
    let k = key item in
    match Groups.find_opt k groups with
    | Some previous -> order, Groups.add k (item :: previous) groups
    | None -> k :: order, Groups.add k [item] groups in
  let order, groups = List.fold_left add ([], Groups.empty) items in
  List.rev_map (fun k -> k, List.rev (Groups.find k groups)) order

let chunk ~size source =
  let rec next input () =
    let rec read remaining reversed input =
      if remaining = 0 then Seq.Cons (List.rev reversed, next input) else
      match input () with
      | Seq.Cons (item,tail) -> read (remaining - 1) (item :: reversed) tail
      | Seq.Nil ->
          match reversed with
          | [] -> Seq.Nil
          | _ -> Seq.Cons (List.rev reversed, Seq.empty) in
    read size [] input in
  if size < 1 then None else Some (next source)
