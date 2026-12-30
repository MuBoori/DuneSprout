let render assets ~brand ~title ~duration ~steps ~footer ~links ~switch =
  let open Framework_view.View in
  let navigation = List.map (fun (label, destination) ->
    match destination with None -> text label | Some url -> a url ~label) links in
  let label, url = switch in
  layout ~title:(brand ^ " | " ^ title) ?assets
    ~header:[p [text brand]; p [a url ~label]; p navigation]
    ~footer:[p [text footer]] [
      p [text duration]; h1 [text title];
      unordered_list ~item:(fun step -> [p [text step]]) steps
    ]
