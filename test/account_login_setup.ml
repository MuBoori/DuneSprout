let () = exit (match Sys.argv with
  | [| _; address |] -> Account_setup_operator.run address
  | _ -> Account_setup_operator.invalid_input ())
