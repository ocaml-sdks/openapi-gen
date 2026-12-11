(* Normalise.snake: words split at a lowercase-to-capital change and before
   the last capital of an acronym followed by a word (HTTPServer), but not
   before a plural s (IPs) or a version v (IPv4, TLSvQUIC). DoS and DDoS
   are one word. *)
let () =
  List.iter
    (fun s -> Printf.printf "%-18s %s\n" s (Openapi_gen.Normalise.snake s))
    [
      "userId";
      "userID";
      "IDs";
      "HTTPServer";
      "XMLHttpRequest";
      "APIKey";
      "OAuth";
      "ETag";
      "URLs";
      "missingUUIDs";
      "IPv4Range";
      "gatewayIPv4";
      "externalIPs";
      "IPsAllowed";
      "TLSv1.2";
      "HTTPv2";
      "DDoS";
      "DDoSDynamicRule";
      "uniqASNs";
      "getX";
      "isA";
      "aBC";
      "snake_case";
      "kebab-case";
      "KVId";
      "APIId";
      "VPCId";
      "URLTo";
      "isHTTPOk";
      "MyID";
      "ToJSON";
      "IsIPv4";
      "OnURLChange";
      "V2API";
      "S3URL";
      "IpACL";
      "NSEC3PARAM";
      "ADM1S";
      "getAId";
      "DoS";
      "antiDoS";
      "DoSomething";
      "IPsec";
      "TLSv1_2";
      "ASNs";
      "ShowsVersion";
      "TLSvQUIC";
    ]
