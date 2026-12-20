def image:
  type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._/:@-]*@sha256:[0-9a-f]{64}$")
  and (contains(":latest@") | not);
def ip:
  if type != "string" or (test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$") | not) then error("IPv4")
  else split(".") | map(if (length > 1 and startswith("0")) then error("IPv4") else tonumber end)
    | if all(.[]; . >= 0 and . <= 255) then reduce .[] as $n (0; . * 256 + $n) else error("IPv4") end end;
def cidr:
  split("/") as $p | ($p[0] | ip) as $n | ($p[1] | tonumber) as $bits
  | if ($p|length) != 2 or $bits < 0 or $bits > 32 or ($bits|floor) != $bits then error("CIDR")
    else pow(2; 32 - $bits) as $size
    | if ($n % $size) != 0 then error("CIDR") else {lo:$n, hi:($n+$size-1)} end end;
def valid_config:
  . as $c
  | all(.. | strings; test("[\u0000-\u001f\u007f]") | not)
  and .schema_version == 1 and .host.os == "ubuntu-24.04"
  and (.host.install_dir | type == "string" and test("^/[A-Za-z0-9_./-]+$") and (split("/")|length) >= 3)
  and (.project | type == "string" and test("^[a-z][a-z0-9-]{0,31}$"))
  and (all([.domains.zone,.domains.panel,.domains.subscription,.domains.proxy][];
    type == "string" and length <= 253 and test("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$")
    and (. == $c.domains.zone or endswith("." + $c.domains.zone))))
  and ([.domains.panel,.domains.subscription,.domains.proxy] | unique | length == 3)
  and (.images.sui | image) and (.images.caddy | image)
  and (.host.public_ipv4 == null or ((.host.public_ipv4 | ip) >= 0))
  and (.ports | .subscription_internal == 2096 and .http_tcp == 80 and .https_tcp == 443
    and all([.proxy_tcp,.panel_loopback][]; type == "number" and floor == . and . >= 1024 and . <= 65535)
    and ([.proxy_tcp,.panel_loopback,2096] | unique | length == 3))
  and (.ports.proxy_range == null or (
    (.ports.proxy_range == "tcp" or .ports.proxy_range == "tcp+udp")
    and all([.ports.panel_loopback,.ports.proxy_tcp,.host.ssh_port // 22][]; . < 30000 or . > 31000)))
  and .acme.server == "letsencrypt" and .acme.keylength == "ec-384"
  and (.acme.email | type == "string" and test("^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$"))
  and (.acme.executable | type == "string" and test("^/[A-Za-z0-9_./-]+$"))
  and .cloudflare.token_env == "CF_Token"
  and (.cloudflare.zone_id == null or (.cloudflare.zone_id | type == "string" and test("^[0-9a-f]{32}$")))
  and (all([.panel_path,.subscription_path][]; type == "string" and test("^/([A-Za-z0-9_-]+/)*$")))
  and (.probe_url | type == "string" and test("^https://[A-Za-z0-9.-]+(:443)?/[A-Za-z0-9_./-]*$"))
  and ((.network.subnet | cidr) as $s | (.network.dynamic_range | cidr) as $p
    | ([.network.gateway,.network.caddy_ip,.network.sui_ip] | map(ip)) as $a
    | $p.lo >= $s.lo and $p.hi <= $s.hi and ($a|unique|length) == 3
    and all($a[]; . > $s.lo and . < $s.hi and (. < $p.lo or . > $p.hi)));
if valid_config then . else error("config") end
