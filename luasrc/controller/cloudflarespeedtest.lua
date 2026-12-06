module("luci.controller.cloudflarespeedtest", package.seeall)

local PID_FILE = "/tmp/cfst_run.pid"
local PROXY_STATE = "/tmp/cfst_proxy_state"
local MAX_IPLIST_SIZE = 2 * 1024 * 1024

-- Get package version from Makefile (injected at build time via control file)
local function get_version()
	local v = luci.sys.exec("opkg info luci-app-cloudflarespeedtest 2>/dev/null | grep '^Version:' | cut -d' ' -f2")
	if v and #v > 0 then
		return v:match("^%s*(.-)%s*$")
	end
	return "unknown"
end

-- Matches IPv4, IPv4/CIDR and IPv6 (optionally with prefix length).
-- Note: Lua pattern parentheses are plain captures; a trailing %/? style
-- modifier must not assume group semantics, hence the explicit alternatives.
local function is_valid_ip_line(line)
	if line:match("^%d+%.%d+%.%d+%.%d+/?%d*$") then
		return true
	end
	-- IPv6: hex groups and colons, with optional /prefix suffix
	if line:find(":", 1, true) and
	   (line:match("^[%x:]+$") or line:match("^[%x:]+/%d+$")) then
		return true
	end
	return false
end

function index()
	if not nixio.fs.access("/etc/config/cloudflarespeedtest") then
		return
	end

	local page
	page = entry({"admin", "services", "cloudflarespeedtest"}, firstchild(), _("Cloudflare Speed Test"), 99)
	page.dependent = false
	page.acl_depends = {"luci-app-cloudflarespeedtest"}

	entry({"admin", "services", "cloudflarespeedtest", "general"}, cbi("cloudflarespeedtest/cloudflarespeedtest"), _("Basic Settings"), 1)
	entry({"admin", "services", "cloudflarespeedtest", "dns"}, cbi("cloudflarespeedtest/cf_dns"), _("Cloudflare DNS"), 2)
	entry({"admin", "services", "cloudflarespeedtest", "logread"}, cbi("cloudflarespeedtest/logread"), _("Logs"), 3)

	entry({"admin", "services", "cloudflarespeedtest", "status"}, call("act_status")).leaf = true
	entry({"admin", "services", "cloudflarespeedtest", "stop"}, call("act_stop"))
	entry({"admin", "services", "cloudflarespeedtest", "start"}, call("act_start"))
	entry({"admin", "services", "cloudflarespeedtest", "getlog"}, call("get_log"))
	entry({"admin", "services", "cloudflarespeedtest", "clearlog"}, call("act_clearlog"))
	entry({"admin", "services", "cloudflarespeedtest", "getiplist"}, call("act_get_iplist"))
	entry({"admin", "services", "cloudflarespeedtest", "saveiplist"}, call("act_save_iplist"))
	entry({"admin", "services", "cloudflarespeedtest", "updateiplist"}, call("act_update_iplist"))
	entry({"admin", "services", "cloudflarespeedtest", "version"}, call("act_version")).leaf = true
end

function act_status()
	local e = {}
	-- [.] bracket trick avoids matching the checking shell's own cmdline
	e.running = luci.sys.call("pgrep -f 'cloudflarespeedtest[.]sh' >/dev/null") == 0
	luci.http.prepare_content("application/json")
	luci.http.write_json(e)
end

function act_stop()
	-- SIGTERM first so the script's trap can restore proxy plugins,
	-- then force-kill leftovers
	if nixio.fs.access(PID_FILE) then
		local pid = luci.sys.exec("cat " .. PID_FILE .. " 2>/dev/null"):match("^%s*(%d+)%s*$")
		if pid then
			luci.sys.call("kill -TERM " .. pid .. " 2>/dev/null")
		end
	end
	-- Note the [.] bracket trick: the calling sh -c cmdline contains the pattern
	-- literally, so a plain "cloudflarespeedtest.sh" would match itself
	luci.sys.call("i=0; while pgrep -f 'cloudflarespeedtest[.]sh start' >/dev/null && [ $i -lt 10 ]; do sleep 1; i=$((i+1)); done")
	luci.sys.call("pgrep -f 'cloudflarespeedtest[.]sh start' | xargs -r kill -9 2>/dev/null")
	luci.sys.call("pgrep -x cfst | xargs -r kill -9 2>/dev/null")
	-- Restore proxies in case the script was killed before its trap ran
	luci.sys.call("[ -s " .. PROXY_STATE .. " ] && /usr/bin/cloudflarespeedtest/cloudflarespeedtest.sh restoreproxies")
	luci.http.write("")
end

function act_start()
	act_stop()
	luci.sys.call("/usr/bin/cloudflarespeedtest/cloudflarespeedtest.sh start &")
	luci.http.write("")
end

function get_log()
	-- Read last 100 lines for speed
	local raw = luci.sys.exec("tail -n 100 /var/log/cloudflarespeedtest.log 2>/dev/null") or ""
	-- Filter out cfst progress lines (they contain a '%' download percentage)
	-- but keep normal log lines even if they contain brackets, e.g. "Best IP: 1.2.3.4 [HKG]"
	local filtered = ""
	for line in raw:gmatch("([^\n]+)") do
		if not line:match("%%") and line:match("%S") then
			filtered = filtered .. line .. "\n"
		end
	end
	luci.http.prepare_content("text/plain; charset=utf-8")
	luci.http.write(filtered)
end

function act_clearlog()
	luci.sys.call("> /var/log/cloudflarespeedtest.log")
	luci.http.prepare_content("application/json")
	luci.http.write_json({ok = true})
end

function act_get_iplist()
	local fs = require "nixio.fs"
	local e = {}
	e.ipv4 = fs.readfile("/usr/share/CloudflareSpeedTest/ip.txt") or ""
	e.ipv6 = fs.readfile("/usr/share/CloudflareSpeedTest/ipv6.txt") or ""
	luci.http.prepare_content("application/json")
	luci.http.write_json(e)
end

function act_save_iplist()
	luci.http.prepare_content("application/json")
	local content = luci.http.formvalue("content") or ""
	local ip_type = luci.http.formvalue("type") or "ipv4"

	if #content > MAX_IPLIST_SIZE then
		luci.http.write_json({ok = false, error = "Content too large (max 2MB)"})
		return
	end

	-- Validate every non-empty line looks like an IP or CIDR
	local bad_lines = 0
	for line in content:gmatch("[^\r\n]+") do
		if not is_valid_ip_line(line) then
			bad_lines = bad_lines + 1
			if bad_lines > 5 then break end
		end
	end
	if bad_lines > 0 then
		luci.http.write_json({ok = false, error = "Invalid IP/CIDR format (" .. bad_lines .. " bad lines)"})
		return
	end

	if ip_type == "ipv6" then
		nixio.fs.writefile("/usr/share/CloudflareSpeedTest/ipv6.txt", content)
	else
		nixio.fs.writefile("/usr/share/CloudflareSpeedTest/ip.txt", content)
	end

	luci.http.write_json({ok = true})
end

function act_update_iplist()
	luci.sys.call("/usr/bin/cloudflarespeedtest/cloudflarespeedtest.sh updateiplist")
	luci.http.prepare_content("application/json")
	luci.http.write_json({ok = true})
end

function act_version()
	luci.http.prepare_content("application/json")
	luci.http.write_json({version = get_version()})
end
