type choice = Approved | Public
val select : Framework_http.Http.response option -> choice -> Framework_http.Http.response
val observe : 'a -> 'a -> bool * int * bool
