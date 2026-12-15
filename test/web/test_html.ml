(* The HTML of the Web UI: what is escaped where. *)

open Keystile_web.Html
open HTML

let check what expected node =
  Alcotest.(check string) what expected (to_string node)

let test name f = Alcotest.test_case name `Quick f

let tests =
  [
    test "text escapes &, < and >" (fun () ->
        check "text" "<p>a &amp; b &lt;b&gt; \"q\" 'q'</p>"
          (p [] [ txt "%s" "a & b <b> \"q\" 'q'" ]);
        check "script in text"
          "<div>&lt;script&gt;alert(1)&lt;/script&gt;</div>"
          (div [] [ txt "%s" "<script>alert(1)</script>" ]));
    test "attribute values escape quotes as well" (fun () ->
        check "both quotes"
          "<div class=\"a&amp;b &lt;i&gt; &quot;d&quot; &#x27;s&#x27;\"></div>"
          (div [ class_ "%s" "a&b <i> \"d\" 's'" ] []);
        check "no way out of the value"
          "<input value=\"&quot; onfocus=&quot;alert(1)\">"
          (input [ value "%s" "\" onfocus=\"alert(1)" ]);
        check "single quotes too" "<input value=\"&#x27; onfocus=&#x27;x\">"
          (input [ value "%s" "' onfocus='x" ]));
    test "elements that hold one text escape it" (fun () ->
        check "script" "<script>&lt;/script&gt;&lt;b&gt;</script>"
          (script [] "%s" "</script><b>");
        check "textarea" "<textarea>&lt;/textarea&gt;&lt;b&gt;</textarea>"
          (textarea [] "%s" "</textarea><b>");
        check "title" "<title>&lt;/title&gt;</title>" (title [] "%s" "</title>");
        check "option" "<option value=\"x\">a &amp; b</option>"
          (option [ value "x" ] "%s" "a & b"));
    test "URLs are percent-encoded, and their scheme is not checked" (fun () ->
        check "path and query" "<a href=\"/a%20b?x=1&amp;y=%3C%22%3E\"></a>"
          (a [ href "%s" "/a b?x=1&y=<\">" ] []);
        check "javascript: is kept" "<a href=\"javascript:alert(1)\"></a>"
          (a [ href "%s" "javascript:alert(1)" ] []);
        check "action" "<form action=\"/x%22%3E\"></form>"
          (form [ action "%s" "/x\">" ] []);
        check "src" "<script src=\"/x%3C\"></script>" (script [ src "/x<" ] "");
        check "hx-get" "<div data-hx-get=\"/x%20y\"></div>"
          (div [ Hx.get "/x y" ] []));
    test "empty, boolean and missing attributes" (fun () ->
        check "empty value" "<input value=\"\">" (input [ value "" ]);
        check "empty URL" "<a href=\"\"></a>" (a [ href "" ] []);
        check "boolean" "<input required checked>" (input [ required; checked ]);
        check "missing" "<input id=\"x\">" (input [ null_; id "x"; null_ ]);
        check "true and false"
          "<div aria-hidden=\"true\" data-hx-boost=\"false\"></div>"
          (div [ Aria.hidden true; Hx.boost false ] []));
    test "nodes, raw HTML and the doctype" (fun () ->
        check "null" "<br>a<hr>" (null [ br []; txt "a"; hr [] ]);
        check "raw" "<svg><use href=\"#i\"/></svg>"
          (raw "<svg><use href=\"#i\"/></svg>");
        check "added attribute comes first" "<input id=\"b\" name=\"a\">"
          (input [ name "a" ] +@ id "b");
        check "a text takes no attribute" "x" (txt "x" +@ id "b");
        check "doctype" "<!DOCTYPE html>\n<html lang=\"en\"></html>"
          (html [ lang "en" ] []));
  ]

let () = Alcotest.run "keystile.web.html" [ ("html", tests) ]
