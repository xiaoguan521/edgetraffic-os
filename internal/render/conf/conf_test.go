package conf

import (
	"strings"
	"testing"
)

func TestParseBasic(t *testing.T) {
	src := `# comment
gzip on;
server {
    listen 80;   # trailing
    server_name a.example.com "b.example.com";
    location /api/ {
        proxy_pass http://up_api;
        add_header X-A 'single quoted';
    }
}
`
	ds, err := Parse("x.conf", []byte(src))
	if err != nil {
		t.Fatal(err)
	}
	if len(ds) != 2 || ds[0].Name != "gzip" || ds[0].Args[0] != "on" || ds[0].Line != 2 {
		t.Fatalf("top: %+v", ds)
	}
	srv := ds[1]
	if srv.Name != "server" || srv.Block == nil || len(srv.Block) != 3 || srv.Line != 3 {
		t.Fatalf("server: %+v", srv)
	}
	if got := srv.Block[1].Args; len(got) != 2 || got[1] != "b.example.com" {
		t.Fatalf("server_name args %q", got)
	}
	loc := srv.Block[2]
	if loc.Name != "location" || loc.Args[0] != "/api/" || loc.Block[1].Args[1] != "single quoted" || loc.Block[1].Line != 8 {
		t.Fatalf("location %+v", loc)
	}
}

func TestParseErrors(t *testing.T) {
	for name, src := range map[string]string{
		"unterminated":       "gzip on",
		"unclosed block":     "server { listen 80;",
		"extra close":        "}",
		"unterminated quote": `add_header X "abc;`,
		"empty statement":    ";",
		"block without name": "{ }",
	} {
		if _, err := Parse("x", []byte(src)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
}

func TestParseEscapesAndVariables(t *testing.T) {
	ds, err := Parse("x", []byte(`return 200 "a\"b";
rewrite ^/(.*)$ /x/$1 break;
set $v "${host}x";`))
	if err != nil {
		t.Fatal(err)
	}
	if ds[0].Args[1] != `a"b` || ds[1].Args[1] != "/x/$1" || ds[2].Args[1] != "${host}x" {
		t.Fatalf("%q %q %q", ds[0].Args, ds[1].Args, ds[2].Args)
	}
}

func TestDumpSplitsFiles(t *testing.T) {
	dump := `syedge: the configuration file /etc/x/x.conf syntax is ok
# configuration file /etc/x/x.conf:
http {
    include conf.d/*.conf;
}

# configuration file /etc/x/conf.d/a.conf:
server {
    listen 80;
}
`
	files, err := SplitDump([]byte(dump))
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 2 || files[0].Name != "/etc/x/x.conf" || files[1].Name != "/etc/x/conf.d/a.conf" {
		t.Fatalf("%+v", files)
	}
	ds, err := Parse(files[1].Name, files[1].Body)
	if err != nil || ds[0].Name != "server" || ds[0].Line != 1 {
		t.Fatalf("%v %+v", err, ds)
	}
}

func TestPrintRoundTripAndQuoting(t *testing.T) {
	src := `location /a {
    add_header X-A "has space";
    return 200 'semi;colon';
    rewrite ^/(.*)$ /$1 break;
    if ($http_x = "y") { return 403; }
}`
	ds, err := Parse("x", []byte(src))
	if err != nil {
		t.Fatal(err)
	}
	out := Print(ds, 0)
	want := `location  /a  {
    add_header  X-A  "has space";
    return  200  "semi;colon";
    rewrite  ^/(.*)$  /$1  break;
    if  ($http_x  =  y  )  {
        return  403;
    }
}
`
	if out != want {
		t.Fatalf("print:\n%s\nwant:\n%s", out, want)
	}
	// 输出可以重新解析且结果一致
	again, err := Parse("y", []byte(out))
	if err != nil || Print(again, 0) != out {
		t.Fatalf("not stable: %v\n%s", err, Print(again, 0))
	}
}

func TestQuoteNeutralizesInjection(t *testing.T) {
	// 参数中的 ; { } 引号与换行都被引起来，不能闭合指令或块
	for _, a := range []string{"a;b", "a}b", "a{b", `a"b`, "a'b", "a\nb", "a b", "", "#x"} {
		q := Quote(a)
		ds, err := Parse("x", []byte("d "+q+";"))
		if err != nil || len(ds) != 1 || len(ds[0].Args) != 1 || ds[0].Args[0] != a {
			t.Errorf("quote %q -> %s: %v %+v", a, q, err, ds)
		}
	}
	if strings.Contains(Quote("a\nb"), "\n") {
		t.Error("newline must be escaped")
	}
}

func TestParseRawLuaBlocks(t *testing.T) {
	src := `server {
    listen 80;
    server_name lua.example.com;

    location = /lua/route1 {
        set $lua_target "up_b1";
        access_by_lua_block {
            -- don't break on apostrophe or } in comment
            --[[ long comment with } and "quote" ]]
            local cjson = require "cjson.safe"
            local t = { a = "}", b = [[}]] , c = [=[} ]=]=] }
            local arr = {1, 2}
            if #arr > 0 and ngx.req.get_headers()["X-Canary"] == "1" then
                ngx.var.lua_target = "up_b2"
            end
        }
        set_by_lua_block $tag {
            return "v1"
        }
        proxy_pass http://$lua_target;
    }

    location /after {
        return 200 "ok";
    }
}
`
	ds, err := Parse("lua.conf", []byte(src))
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if len(ds) != 1 || ds[0].Name != "server" {
		t.Fatalf("unexpected top directives: %+v", ds)
	}
	srv := ds[0]
	if len(srv.Block) != 4 {
		t.Fatalf("expected 4 directives in server, got %d", len(srv.Block))
	}
	loc1 := srv.Block[2]
	if loc1.Name != "location" || len(loc1.Block) != 4 {
		t.Fatalf("unexpected loc1: %+v", loc1)
	}
	accessLua := loc1.Block[1]
	if accessLua.Name != "access_by_lua_block" || !accessLua.IsBlock() || accessLua.Line != 7 {
		t.Fatalf("unexpected access_by_lua_block: %+v", accessLua)
	}
	if !strings.Contains(accessLua.RawBlock, `require "cjson.safe"`) {
		t.Fatalf("expected RawBlock to retain Lua source, got %q", accessLua.RawBlock)
	}
	setLua := loc1.Block[2]
	if setLua.Name != "set_by_lua_block" || len(setLua.Args) != 1 || setLua.Args[0] != "$tag" || setLua.Line != 17 {
		t.Fatalf("unexpected set_by_lua_block: %+v", setLua)
	}
	proxyPass := loc1.Block[3]
	if proxyPass.Name != "proxy_pass" || proxyPass.Line != 20 {
		t.Fatalf("expected proxy_pass at line 20, got %+v", proxyPass)
	}
	loc2 := srv.Block[3]
	if loc2.Name != "location" || loc2.Line != 23 {
		t.Fatalf("expected second location at line 23, got %+v", loc2)
	}
}

func TestParseRawLuaBlockUnclosed(t *testing.T) {
	src := `server {
    location /x {
        access_by_lua_block {
            if true then
                ngx.exit(403)
            end
    }
}
`
	if _, err := Parse("bad.conf", []byte(src)); err == nil {
		t.Fatal("expected error for unclosed *_by_lua_block")
	}
}
