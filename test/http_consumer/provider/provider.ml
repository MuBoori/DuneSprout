open Framework_http_internal
let endpoint () =
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/fixture") in
  let declaration = Result.get_ok (Declaration.protected_read ~name:"fixture" ~meth:Get ~path ~policy:"read") in
  Contract.bind declaration ~prepare:(fun _ _ -> Ok (17, "approved"))
