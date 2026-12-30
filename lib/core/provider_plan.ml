module type Switch = sig
  type t
  val run : (t -> 'a) -> 'a
  val check : t -> unit
  val on_release : t -> (unit -> unit) -> unit
  val propagate_release_error : exn -> bool
end

module type Graph = sig
  type switch
  type 'a provider
  type 'a key
  type 'a dependencies
  type binding
  type error =
    | Too_many_bindings
    | Duplicate_binding of string
    | Missing_dependency of {provider:string option; dependency:string}
    | Dependency_cycle of string list

  val key : string -> 'a key
  val constant : 'a -> 'a dependencies
  val require : 'a key -> 'a dependencies
  val map2 : ('a -> 'b -> 'c) -> 'a dependencies -> 'b dependencies -> 'c dependencies
  val binding : 'a key -> needs:'b dependencies ->
    acquire:('b -> sw:switch -> ('a,unit) result) -> release:('a -> unit) -> binding
  val compile : binding list -> 'a dependencies -> ('a provider,error) result
end

module Make (Switch : Switch) = struct
  module Names = Set.Make (String)

  type error = Duplicate_provider of string | Unavailable_provider of string | Cleanup_failed of string
  type startup = {sw:Switch.t; mutable acquired:Names.t; cleanup_failure:string option ref}
  type 'a provider = startup -> ('a,error) result

  let return value _ = Ok value
  let bind provider next startup =
    Result.bind (provider startup) (fun value -> next value startup)

  let check_name name =
    let letter = function 'a'..'z' -> true | _ -> false in
    if name = "" || String.length name > 64 || not (letter name.[0]) ||
       not (String.for_all (function '0'..'9' | '-' | '_' | '.' -> true | c -> letter c) name)
    then invalid_arg "invalid provider name"

  let resource ~name ~acquire ~release =
    check_name name;
    fun startup ->
      if Names.mem name startup.acquired then Error (Duplicate_provider name)
      else (
        startup.acquired <- Names.add name startup.acquired;
        Switch.check startup.sw;
        match acquire ~sw:startup.sw with
        | Error () -> Error (Unavailable_provider name)
        | Ok value ->
            Switch.on_release startup.sw (fun () ->
              try release value with
              | error when Switch.propagate_release_error error ->
                  Printexc.raise_with_backtrace error (Printexc.get_raw_backtrace ())
              | _ ->
                  if Option.is_none !(startup.cleanup_failure) then startup.cleanup_failure := Some name);
            Ok value)

  exception Refused of error

  let run_detailed provider use =
    let cleanup_failure = ref None in
    let result =
      try Switch.run (fun sw ->
        let startup = {sw;acquired=Names.empty;cleanup_failure} in
        match provider startup with
        | Error error -> raise (Refused error)
        | Ok value -> Switch.check sw; Ok (use value))
      with Refused error -> Error error in
    result, !cleanup_failure

  let run provider use =
    match run_detailed provider use with
    | Ok _, Some name -> Error (Cleanup_failed name)
    | result, _ -> result

  module Graph = struct
    module By_name = Map.Make (String)

    type switch = Switch.t
    type nonrec 'a provider = 'a provider
    type (_,_) equal = Same : ('a,'a) equal
    type _ identity = ..
    type 'a key = {
      name:string;
      identity:'a identity;
      matches:'b. 'b identity -> ('a,'b) equal option;
    }
    type reference = Key : 'a key -> reference
    type value = Value : 'a key * 'a -> value
    type 'a dependencies = {
      references:reference list;
      nodes:int;
      read:value By_name.t -> 'a;
    }
    type binding =
      | Bind : 'a key * 'b dependencies * ('b -> sw:switch -> ('a,unit) result) * ('a -> unit)
          -> binding
    type error =
      | Too_many_bindings
      | Duplicate_binding of string
      | Missing_dependency of {provider:string option; dependency:string}
      | Dependency_cycle of string list

    let key (type a) name : a key =
      check_name name;
      let module Token = struct type _ identity += Token : a identity end in
      let matches : type b. b identity -> (a,b) equal option = function
        | Token.Token -> Some Same
        | _ -> None in
      {name; identity=Token.Token; matches}

    let constant value = {references=[]; nodes=1; read=(fun _ -> value)}

    let resolved (type a) (key:a key) values : a =
      match By_name.find key.name values with
      | Value (stored,value) ->
          match key.matches stored.identity with
          | Some Same -> value
          | None -> invalid_arg "invalid compiled provider resolution"

    let require key = {references=[Key key]; nodes=1; read=resolved key}

    let map2 combine left right =
      let nodes = 1 + left.nodes + right.nodes in
      if nodes > 255 || List.length left.references + List.length right.references > 64 then
        invalid_arg "provider dependency recipe exceeds its limit";
      let read values =
        let left_value = left.read values in
        let right_value = right.read values in
        combine left_value right_value in
      {references=left.references @ right.references; nodes; read}

    let binding key ~needs ~acquire ~release = Bind (key,needs,acquire,release)
    let binding_name (Bind (key,_,_,_)) = key.name
    let reference_name (Key key) = key.name
    let ordered_references recipe =
      List.sort String.compare (List.map reference_name recipe.references)

    let ( let* ) = Result.bind
    let rec fold step state = function
      | [] -> Ok state
      | entry :: rest ->
          let* state = step state entry in
          fold step state rest

    let validate catalog provider recipe =
      let compare (Key left) (Key right) = String.compare left.name right.name in
      fold (fun () (Key key) ->
        let missing () = Error (Missing_dependency {provider;dependency=key.name}) in
        match By_name.find_opt key.name catalog with
        | Some (Bind (bound,_,_,_)) when Option.is_some (key.matches bound.identity) -> Ok ()
        | _ -> missing ()) () (List.sort compare recipe.references)

    type visit = Visiting | Complete

    let cycle name stack =
      let rec close path = function
        | [] -> invalid_arg "invalid compiled provider cycle"
        | current :: rest ->
            let path = current :: path in
            if current = name then path else close path rest in
      close [name] stack

    let order catalog roots =
      let rec visit stack (marks,ordered) name =
        match By_name.find_opt name marks with
        | Some Complete -> Ok (marks,ordered)
        | Some Visiting -> Error (Dependency_cycle (cycle name stack))
        | None ->
            let (Bind (_,needs,_,_) as binding) = By_name.find name catalog in
            let* marks,ordered = fold (visit (name :: stack))
              (By_name.add name Visiting marks,ordered) (ordered_references needs) in
            Ok (By_name.add name Complete marks,binding :: ordered) in
      let* _,ordered = fold (visit []) (By_name.empty,[]) roots in
      Ok (List.rev ordered)

    let execute ordered roots startup =
      let acquire values (Bind (key,needs,acquire,release)) =
        let provider = resource ~name:key.name
          ~acquire:(fun ~sw ->
            let dependencies = needs.read values in
            Switch.check sw;
            acquire dependencies ~sw)
          ~release in
        let* value = provider startup in
        Ok (By_name.add key.name (Value (key,value)) values) in
      let* values = fold acquire By_name.empty ordered in
      Switch.check startup.sw;
      Ok (roots.read values)

    let compile bindings roots =
      if List.compare_length_with bindings 64 > 0 then Error Too_many_bindings
      else
        let bindings = List.sort (fun left right ->
          String.compare (binding_name left) (binding_name right)) bindings in
        let* catalog = fold (fun catalog binding ->
          let name = binding_name binding in
          if By_name.mem name catalog then Error (Duplicate_binding name)
          else Ok (By_name.add name binding catalog)) By_name.empty bindings in
        let* () = fold (fun () (Bind (key,needs,_,_)) ->
          validate catalog (Some key.name) needs) () bindings in
        let* () = validate catalog None roots in
        let* _ = order catalog (List.map binding_name bindings) in
        let* ordered = order catalog (ordered_references roots) in
        Ok (execute ordered roots)
  end
end
