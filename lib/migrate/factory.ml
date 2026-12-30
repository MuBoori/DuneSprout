type point = {seed : int64; index : int}
type 'a t = point -> 'a
let define f = f
let state transform factory point = transform (factory point)
let maximum_rows = 256
let valid_seed seed = seed >= 0L && seed <= 2147483647L
let valid_count n = n >= 0 && n <= maximum_rows
let generate seed count factory = List.init count (fun index -> factory {seed;index})
let make ~seed ~count factory =
  if valid_seed seed && valid_count count then Some (generate seed count factory) else None
let related ~seed ~parents ~per_parent factory =
  if not (valid_seed seed && valid_count per_parent)
     || List.compare_length_with parents (maximum_rows / (1 + per_parent)) > 0 then None
  else Some (List.map (fun parent -> parent, generate seed per_parent (factory parent)) parents)
