type t = { status : int; headers : (string * string) list; body : string;
           profile : Status_record.profile; attempts : int; redirects : int }
