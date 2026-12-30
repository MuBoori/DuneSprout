module T = Framework_core.Translation
module V = Framework_view.View

let get = Option.get
let en () = get (T.locale "en")
let fr () = get (T.locale "fr")
let message () =
  get (T.message ~key:"notes.summary" T.(Text ("name", Integer ("count", End))))

let interpolate () =
  let en = en () and fr = fr () and message = message () in
  let entry = T.entry message [
    en, "{name}: {count} {{notes}}";
    fr, "{count} notes pour {name} et {name}";
  ] in
  let catalog = get (T.catalog ~fallback:en [entry]) in
  let hostile = "<img src=x>{count}&" in
  let local = get (T.render catalog ~locale:(get (T.locale "fr-CA")) message (hostile, (3, ()))) in
  Alcotest.(check string) "parent locale" "fr" (T.language local);
  Alcotest.(check string) "reordered arguments and literal substitution"
    ("3 notes pour " ^ hostile ^ " et " ^ hostile) (T.text local);
  let view = V.page ~title:"summary" [V.p [V.text (T.text local)]] in
  let paragraph = "p>3 notes pour &lt;img src=x&gt;{count}&amp; et &lt;img src=x&gt;{count}&amp;" in
  Alcotest.(check bool) "rendered as escaped text" true
    (List.mem paragraph (String.split_on_char '<' (V.render view)));
  let fallback = get (T.render catalog ~locale:(get (T.locale "de-DE")) message ("A", (3, ()))) in
  Alcotest.(check string) "explicit fallback" "en" (T.language fallback);
  Alcotest.(check string) "escaped literal braces" "A: 3 {notes}" (T.text fallback)

let message_specific_locale () =
  let en = en () and fr = fr () and ca = get (T.locale "fr-ca") in
  let present = get (T.message ~key:"present" T.End)
  and missing = get (T.message ~key:"missing" T.End) in
  let catalog = get (T.catalog ~fallback:en [
    T.entry present [en,"Hello"; fr,"Bonjour"; ca,"Salut"];
    T.entry missing [en,"Fallback"];
  ]) in
  let localized = Domain.spawn (fun () -> get (T.render catalog ~locale:ca present ())) in
  let fallback = get (T.render catalog ~locale:ca missing ()) in
  let localized = Domain.join localized in
  Alcotest.(check (pair string string)) "exact locale on the same catalog"
    ("fr-ca", "Salut") (T.language localized, T.text localized);
  Alcotest.(check (pair string string)) "missing translation falls back independently"
    ("en","Fallback") (T.language fallback, T.text fallback)

let malformed () =
  let en = en () and fr = fr () and message = message () in
  let valid = "{name} {count}" in
  let make translations = Option.is_some (T.catalog ~fallback:en [T.entry message translations]) in
  List.iter (fun source -> Alcotest.(check bool) "invalid template" false (make [en,source]))
    ["{name}"; "{name} {count} {unknown}"; "{name} {count}}"; "{name{count}";
     "{name} {count}\n"; "{name} {count}\255"; String.make 513 'a'];
  Alcotest.(check bool) "missing fallback" false (make [fr,valid]);
  Alcotest.(check bool) "duplicate locale" false (make [en,valid; get (T.locale "EN"),valid]);
  Alcotest.(check bool) "duplicate message key" false
    (Option.is_some (T.catalog ~fallback:en [T.entry message [en,valid]; T.entry message [en,valid]]));
  Alcotest.(check bool) "duplicate argument name" false
    (Option.is_some (T.message ~key:"example" T.(Text ("x", Integer ("x", End)))));
  let catalog = get (T.catalog ~fallback:en [T.entry message [en,valid]]) in
  Alcotest.(check bool) "foreign declaration" false
    (Option.is_some (T.render catalog ~locale:en
       (get (T.message ~key:"notes.summary" T.(Text ("name", Integer ("count", End))))) ("valid", (2, ()))));
  List.iter (fun value -> Alcotest.(check bool) "invalid argument" false
    (Option.is_some (T.render catalog ~locale:en message (value, (2, ())))))
    ["bad\255"; "embedded\x00nul"; String.make 257 'a']

let bounded_output () =
  let en = en () in
  let message = get (T.message ~key:"large" T.(Text ("x", End))) in
  let catalog pieces = get (T.catalog ~fallback:en [T.entry message [en,String.concat "" pieces]]) in
  let value = String.make 256 'a' in
  let exact = catalog (List.init 16 (fun _ -> "{x}")) in
  Alcotest.(check int) "encoded boundary" 4096
    (String.length (T.text (get (T.render exact ~locale:en message (value, ())))));
  let overflow = catalog (List.init 17 (fun _ -> "{x}")) in
  Alcotest.(check bool) "reject output overflow" false
    (Option.is_some (T.render overflow ~locale:en message (value, ())))

let cardinal_counts () =
  let en = en () and ar = get (T.locale "ar") in
  let key = get (T.cardinal ~key:"notes.count" ~count:"count" T.End) in
  let english = en, T.[One,"one {count}"; Other,"other {count}"] in
  let arabic = ar, T.[Zero,"zero"; One,"one {count}"; Two,"two {count}";
                      Few,"few {count}"; Many,"many {count}"; Other,"other {count}"] in
  let catalog = get (T.catalog ~fallback:en [T.cardinal_entry key [english; arabic]]) in
  let sample locale catalog count language expected =
    let rendered = get (T.render_cardinal catalog ~locale key ~count ()) in
    Alcotest.(check (pair string string)) ("count " ^ string_of_int count)
      (language,expected) (T.language rendered,T.text rendered) in
  let ar_eg = get (T.locale "ar-EG") in
  let min_digits,max_digits,extrema_category =
    if Sys.int_size = 63 then 4,3,"few" else 24,23,"many" in
  let digits value = Int64.(to_int (rem (abs (of_int value)) 100L)) in
  Alcotest.(check (pair int int)) "extreme magnitudes' last two digits"
    (min_digits,max_digits) (digits min_int,digits max_int);
  List.iter (fun (count,category) ->
    sample ar_eg catalog count "ar"
      (if count = 0 then category else category ^ " " ^ string_of_int count))
    [0,"zero"; 1,"one"; 2,"two"; 3,"few"; 10,"few"; 11,"many"; 99,"many";
     100,"other"; 101,"other"; 102,"other"; 103,"few"; 110,"few"; 111,"many";
     -1,"one"; -2,"two"; -3,"few"; -10,"few"; -11,"many"; -99,"many";
     -100,"other"; -102,"other"; min_int,extrema_category; max_int,extrema_category];
  List.iter (fun count ->
    sample en catalog count "en" ((if count=1 || count = -1 then "one " else "other ") ^ string_of_int count))
    [0;1;2;-1;-2;min_int;max_int];
  let fallback_en = get (T.catalog ~fallback:en [T.cardinal_entry key [english]]) in
  sample ar_eg fallback_en 3 "en" "other 3";
  let fallback_ar = get (T.catalog ~fallback:ar [T.cardinal_entry key [arabic]]) in
  sample en fallback_ar 3 "ar" "few 3"

let grouped_integer () =
  let en = en () and de = get (T.locale "de") and fr = fr () in
  let message = get (T.message ~key:"inventory" T.(Integer ("count", End))) in
  let source = "{count,number} / {count}" in
  let ar = get (T.locale "ar") and eg = get (T.locale "ar-EG") in
  let us = get (T.locale "EN-us") and germany = get (T.locale "de-DE") in
  let catalog = get (T.catalog ~fallback:en [T.entry message
    (List.map (fun loc -> loc,source) [en;de;us;germany;ar;eg])]) in
  let sample locale value grouped =
    let rendered = get (T.render catalog ~locale message (value, ())) in
    Alcotest.(check string) "formatted and plain" (grouped ^ " / " ^ string_of_int value) (T.text rendered) in
  sample en 0 "0"; sample de 999 "999"; sample en 1000 "1,000";
  sample (get (T.locale "de-AT")) (-1234567) "-1.234.567";
  List.iter (fun (locale,expected) ->
    Alcotest.(check string) "exact authored locale" expected
      (T.language (get (T.render catalog ~locale message (1234, ())))))
    [us,"en-us";germany,"de-de"];
  sample us 1234 "1,234"; sample germany 1234 "1.234";
  sample fr 1000001 "1,000,001";
  sample eg 0 "٠"; sample eg (-1234) "\u{061C}-١٬٢٣٤";
  sample ar (-1234) "\u{200E}-1,234";
  sample de min_int (if Sys.int_size = 63 then "-4.611.686.018.427.387.904" else "-1.073.741.824");
  let text = get (T.message ~key:"text" T.(Text ("count", End))) in
  Alcotest.(check bool) "formatter requires an integer declaration" true
    (Option.is_none (T.catalog ~fallback:en [T.entry text [en,source]]));
  Alcotest.(check bool) "unsupported authored number format" true
    (Option.is_none (T.catalog ~fallback:en [T.entry message [en,source;fr,source]]));
  let budget = get (T.message ~key:"budget" T.(Text ("x", Integer ("n", End)))) in
  let source = String.concat "" (List.init 15 (fun _ -> "{x}")) ^ String.make 251 'a' ^ "{n,number}" in
  let catalog = get (T.catalog ~fallback:en [T.entry budget [en,source;eg,source]]) in
  let result locale n = T.render catalog ~locale budget (String.make 256 'x', (n, ())) in
  Alcotest.(check int) "exact grouped byte limit" 4096 (String.length (T.text (get (result en 1000))));
  Alcotest.(check bool) "grouped overflow" true (Option.is_none (result en 10000));
  Alcotest.(check bool) "encoded Arabic digit bytes count toward limit" true (Option.is_none (result eg 1000));
  let key = get (T.cardinal ~key:"total" ~count:"count" T.End) in
  let counts = get (T.catalog ~fallback:en [T.cardinal_entry key [en,T.[One,"one"; Other,"{count,number}"]]]) in
  Alcotest.(check string) "cardinal count" "2,001" (T.text (get (T.render_cardinal counts ~locale:fr key ~count:2001 ())))

let calendar_dates () =
  let create (year,month,day) = T.date ~year ~month ~day in
  List.iter (fun fields -> Alcotest.(check bool) "invalid date" true (Option.is_none (create fields)))
    [0,1,1; 10000,1,1; 2000,0,1; 2000,13,1; 2000,1,0; 2024,4,31; 1900,2,29;
     2100,2,29; 2023,2,29; 2000,2,30; min_int,max_int,min_int];
  List.iter (fun fields -> ignore (get (create fields))) [1,1,1; 9999,12,31; 2000,2,29; 2024,2,29];
  for year = 1800 to 2199 do
    for month = 1 to 12 do
      for day = 1 to 31 do
        let fields = year,month,day in
        if Option.is_some (create fields) <> Option.is_some (Ptime.of_date fields) then
          Alcotest.failf "Gregorian calendar mismatch %04d-%02d-%02d" year month day
      done
    done
  done;
  let en = en () and de = get (T.locale "de") and ar = get (T.locale "ar") and eg = get (T.locale "ar-EG") in
  let key = get (T.message ~key:"due" T.(Date ("due", End))) in
  let translations = List.map (fun loc -> loc,"{due}") [en;de;ar;eg] in
  let catalog = get (T.catalog ~fallback:en [T.entry key translations]) in
  let sample locale fields expected =
    let rendered = get (T.render catalog ~locale key (get (create fields), ())) in
    Alcotest.(check string) "localized date" expected (T.text rendered) in
  sample (fr ()) (2000,2,29) "2/29/2000";
  sample (get (T.locale "de-AT")) (1,1,2) "2.1.1";
  sample ar (2024,2,9) "9\u{200F}/2\u{200F}/2024";
  sample eg (2024,2,9) "٩\u{200F}/٢\u{200F}/٢٠٢٤";
  Alcotest.(check bool) "unsupported authored date locale" true
    (Option.is_none (T.catalog ~fallback:en [T.entry key ((fr (),"{due}") :: translations)]));
  Alcotest.(check bool) "integer formatter refuses dates" true
    (Option.is_none (T.catalog ~fallback:en [T.entry key [en,"{due,number}"]]))

let language_preferences () =
  let en = en () and de = get (T.locale "de") and fr = fr () in
  let key = get (T.message ~key:"stock" T.(Integer ("n", End))) in
  let another = get (T.message ~key:"label" T.End) in
  let count = get (T.cardinal ~key:"items" ~count:"n" T.End) in
  let ar = get (T.locale "ar-EG") in
  let catalog = get (T.catalog ~fallback:en [
    T.entry key [en,"{n,number}"; de,"{n,number}"];
    T.entry another [en,"label"; fr,"nom"];
    T.cardinal_entry count [en,T.[One,"one";Other,"other"];
      ar,T.[Zero,"zero";One,"one";Two,"two";Few,"{n,number}";Many,"many";Other,"other"]]]) in
  let sample header expected =
    let value = get (T.render_preferred catalog ~preferences:(T.preferences header) key (1000, ())) in
    Alcotest.(check (pair string string)) "selected stock" expected (T.language value,T.text value) in
  List.iter (fun raw -> sample (Some raw) ("de","1.000"))
    ["fr,de-AT;q=0.8,en;q=0.1"; "de;q=0.7,en;q=0.7"; "en;q=0,de";
     "bogus;q=9, de-DE"; "en;q=0,*;q=1,de;q=0.8"; "en;q=0,*"; "en;q=0.1,*"; "de;q=1,en;q=0.8,de;q=0.1"; "de;q=0.1,*;q=0,*;q=1"; String.make 254 ' ' ^ "de"];
  List.iter (fun raw -> sample raw ("en","1,000"))
    [None; Some "*"; Some "de;q=1,en;q=0.8,de;q=0"; Some "de;q=0,de-AT;q=1"; Some "de-AT;q=1,en;q=0.8,de;q=0.1"; Some "de;q=0"; Some "en;q=0.7,de;q=0.7";
     Some (String.make 255 ' ' ^ "de"); Some (String.concat "," (List.init 17 (fun _ -> "de")))];
  let header = Some "fr, de, en" in
  let other = get (T.render_preferred catalog ~preferences:(T.preferences header) another ()) in
  Alcotest.(check string) "same preference, message-specific locale" "nom" (T.text other);
  let plural = get (T.render_cardinal_preferred catalog ~preferences:(T.preferences (Some "ar-EG,en;q=0.5"))
    count ~count:3 ()) in
  Alcotest.(check (pair string string)) "negotiated plural and numbering" ("ar-eg","٣")
    (T.language plural,T.text plural);
  let foreign = get (T.message ~key:"stock" T.(Integer ("n", End))) in
  Alcotest.(check bool) "identity check before rendering" true
    (Option.is_none (T.render_preferred catalog ~preferences:(T.preferences header) foreign (1, ())))

let malformed_cardinal () =
  let en = en () and fr = fr () and ar = get (T.locale "ar") in
  let key = get (T.cardinal ~key:"notes.count" ~count:"count" T.(Text ("name", End))) in
  let valid = T.[One,"{name}"; Other,"{count} for {name}"] in
  let admits entries = Option.is_some (T.catalog ~fallback:en [T.cardinal_entry key entries]) in
  Alcotest.(check bool) "complete forms may omit count" true (admits [en,valid]);
  List.iter (fun forms -> Alcotest.(check bool) "bad form set" false (admits [en,forms]))
    [T.[One,"{name}"]; T.[One,"{name}";One,"{name}";Other,"{name}"];
     T.[One,"{name}";Other,"{name}";Two,"{name}"]; T.[One,"{count}";Other,"{name}"]];
  Alcotest.(check bool) "unsupported authored language" false (admits [en,valid;fr,valid]);
  Alcotest.(check bool) "Arabic requires all six forms" false (admits [en,valid;ar,valid]);
  Alcotest.(check bool) "count name cannot collide with another parameter" false
    (Option.is_some (T.cardinal ~key:"notes.count" ~count:"name" T.(Text ("name", End))))

let () =
  Alcotest.run "translation" ["catalog", [
    Alcotest.test_case "typed interpolation and fallback" `Quick interpolate;
    Alcotest.test_case "malformed templates and arguments" `Quick malformed;
    Alcotest.test_case "per-message locale resolution across domains" `Quick message_specific_locale;
    Alcotest.test_case "CLDR signed integer cardinal boundaries" `Quick cardinal_counts;
    Alcotest.test_case "invalid cardinal declarations and translations" `Quick malformed_cardinal;
    Alcotest.test_case "grouped integers follow the resolved translation" `Quick grouped_integer;
    Alcotest.test_case "validated Gregorian dates follow the resolved translation" `Quick calendar_dates;
    Alcotest.test_case "bounded message-specific language preferences" `Quick language_preferences;
    Alcotest.test_case "result byte budget" `Quick bounded_output;
  ]]
