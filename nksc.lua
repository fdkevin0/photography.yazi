-- Pure Lua 5.4 Nikon NX Studio (.nksc) sidecar reader, surgical patcher, and rating/label CLI.
-- Preserves all NX Studio develop edits (<nine:NineEdits>, <nine:Trim>, GPS, IPTC) byte-for-byte
-- while keeping outer <nine:*> and embedded Base64 <ast:XMLPackets> (<xmp:*>) in sync.
local config = require(".config")
local util = require(".util")

local M = {}

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC = {}
local B64_DEC = {}
for i = 1, 64 do
	local ch = B64_CHARS:sub(i, i)
	B64_ENC[i - 1] = ch
	B64_DEC[ch:byte()] = i - 1
end

local NS = {
	sdc = "http://ns.nikon.com/sdc/1.0/",
	ast = "http://ns.nikon.com/asteroid/1.0/",
	astype = "http://ns.nikon.com/asteroid/Types/1.0/",
	nine = "http://ns.nikon.com/nine/1.0/",
	xmp = "http://ns.adobe.com/xap/1.0/",
}

local MS_RATING_MAP = { [-1] = 0, [0] = 0, [1] = 1, [2] = 25, [3] = 50, [4] = 75, [5] = 99 }
local UTF8_BOM = "\239\187\191"

function M.base64_encode(bytes, line_len, line_sep)
	local out = {}
	local n = #bytes
	local i = 1
	while i <= n do
		local b1 = bytes:byte(i)
		local b2 = i + 1 <= n and bytes:byte(i + 1) or nil
		local b3 = i + 2 <= n and bytes:byte(i + 2) or nil
		local c1 = b1 >> 2
		local c2 = ((b1 & 0x03) << 4) | ((b2 or 0) >> 4)
		local c3 = b2 and (((b2 & 0x0F) << 2) | ((b3 or 0) >> 6)) or nil
		local c4 = b3 and (b3 & 0x3F) or nil
		out[#out + 1] = B64_ENC[c1] .. B64_ENC[c2] .. (c3 and B64_ENC[c3] or "=") .. (c4 and B64_ENC[c4] or "=")
		i = i + 3
	end
	local encoded = table.concat(out)
	if not line_len or line_len <= 0 or #encoded <= line_len then
		return encoded
	end
	local sep = line_sep or "\n"
	local lines = {}
	for pos = 1, #encoded, line_len do
		lines[#lines + 1] = encoded:sub(pos, pos + line_len - 1)
	end
	return table.concat(lines, sep)
end

function M.base64_decode(str)
	if type(str) ~= "string" then
		return nil, "invalid base64 input"
	end
	local clean = str:gsub("&#x[0-9a-fA-F]+;", ""):gsub("&#[0-9]+;", ""):gsub("%s+", "")
	local n = #clean
	if n == 0 then
		return ""
	end
	if n % 4 ~= 0 then
		return nil, "invalid base64 length"
	end

	local out = {}
	local i = 1
	while i <= n do
		local b1, b2, b3, b4 = clean:byte(i, i + 3)
		local v1, v2 = B64_DEC[b1], B64_DEC[b2]
		if not v1 or not v2 then
			return nil, "invalid base64 character"
		end
		local pad3 = b3 == 61 -- '='
		local pad4 = b4 == 61
		if pad3 and not pad4 then
			return nil, "invalid base64 padding"
		end
		if (pad3 or pad4) and i + 3 ~= n then
			return nil, "unexpected base64 padding before end"
		end
		local v3 = pad3 and 0 or B64_DEC[b3]
		local v4 = pad4 and 0 or B64_DEC[b4]
		if not v3 or not v4 then
			return nil, "invalid base64 character"
		end

		local triple = (v1 << 18) | (v2 << 12) | (v3 << 6) | v4
		if pad3 then
			out[#out + 1] = string.char((triple >> 16) & 0xFF)
		elseif pad4 then
			out[#out + 1] = string.char((triple >> 16) & 0xFF, (triple >> 8) & 0xFF)
		else
			out[#out + 1] = string.char((triple >> 16) & 0xFF, (triple >> 8) & 0xFF, triple & 0xFF)
		end
		i = i + 4
	end
	return table.concat(out)
end

local function xml_escape(s)
	return tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;")
end

local function xml_unescape(s)
	return tostring(s)
		:gsub("&#x([0-9a-fA-F]+);", function(h)
			local cp = tonumber(h, 16)
			return (cp and cp >= 0 and cp <= 0x10FFFF) and utf8.char(cp) or ""
		end)
		:gsub("&#([0-9]+);", function(d)
			local cp = tonumber(d, 10)
			return (cp and cp >= 0 and cp <= 0x10FFFF) and utf8.char(cp) or ""
		end)
		:gsub("&apos;", "'")
		:gsub("&quot;", '"')
		:gsub("&gt;", ">")
		:gsub("&lt;", "<")
		:gsub("&amp;", "&")
end

local function escape_lua_pat(s) return s:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1") end

-- Locate all `<rdf:Description ...>` blocks with their open/close byte spans.
local function find_rdf_descriptions(xml)
	local descs, pos = {}, 1
	while true do
		local s, e = xml:find("<rdf:Description[%s>/]", pos)
		if not s then
			break
		end
		local close_pos = xml:sub(e, e) == ">" and e or xml:find(">", e, true)
		if not close_pos then
			break
		end
		local self_closing = xml:sub(close_pos - 1, close_pos) == "/>"
		local close_start = nil
		if not self_closing then
			close_start = xml:find("</rdf:Description>", close_pos + 1, true)
		end
		descs[#descs + 1] = {
			open_start = s,
			open_end = close_pos,
			self_closing = self_closing,
			close_start = close_start,
		}
		pos = close_pos + 1
	end
	return descs
end

local function has_rdf_description(xml) return #find_rdf_descriptions(xml) > 0 end

-- Read a scalar RDF property from either child element (`<ns:Name>val</ns:Name>`)
-- or any `<rdf:Description ... ns:Name="val">` attribute form.
local function find_rdf_prop(xml, tag)
	local ptag = escape_lua_pat(tag)
	local val = xml:match("<" .. ptag .. ">([^<]*)</" .. ptag .. ">")
		or xml:match("<" .. ptag .. "%s[^>]*>([^<]*)</" .. ptag .. ">")
	if val ~= nil then
		return xml_unescape(val)
	end
	if xml:find("<" .. ptag .. "%s*/>") then
		return ""
	end
	for _, desc in ipairs(find_rdf_descriptions(xml)) do
		local desc_tag = xml:sub(desc.open_start, desc.open_end)
		local attr = desc_tag:match("%s" .. ptag .. '="([^"]*)"') or desc_tag:match("%s" .. ptag .. "='([^']*)'")
		if attr ~= nil then
			return xml_unescape(attr)
		end
	end
	return nil
end

local function ancestor_open_tag(xml, tag_name, before_pos)
	local s, e = xml:find("<" .. tag_name .. "[%s>]", 1)
	if not s or s >= before_pos then
		return nil
	end
	local close_pos = xml:sub(e, e) == ">" and e or xml:find(">", e, true)
	if not close_pos or close_pos >= before_pos then
		return nil
	end
	return xml:sub(s, close_pos)
end

local function xmlns_in_scope(xml, target, prefix)
	local needle = "xmlns:" .. prefix .. "="
	if xml:sub(target.open_start, target.open_end):find(needle, 1, true) then
		return true
	end
	local rdf_tag = ancestor_open_tag(xml, "rdf:RDF", target.open_start)
	if rdf_tag and rdf_tag:find(needle, 1, true) then
		return true
	end
	local meta_tag = ancestor_open_tag(xml, "x:xmpmeta", target.open_start)
	return meta_tag ~= nil and meta_tag:find(needle, 1, true) ~= nil
end

local function remove_line_span(xml, s, e)
	local line_start = s
	while line_start > 1 do
		local ch = xml:sub(line_start - 1, line_start - 1)
		if ch ~= " " and ch ~= "\t" then
			break
		end
		line_start = line_start - 1
	end
	local line_end = e
	if xml:sub(line_end + 1, line_end + 2) == "\r\n" then
		line_end = line_end + 2
	elseif xml:sub(line_end + 1, line_end + 1) == "\n" then
		line_end = line_end + 1
	end
	return xml:sub(1, line_start - 1) .. xml:sub(line_end + 1)
end

-- Insert `fragment` into a single `<rdf:Description>` while declaring any missing `ns_decls`
-- on that exact same `<rdf:Description>` (preserving XML namespace-scope invariants).
local function insert_into_rdf_description(xml, fragment, ns_decls)
	local descs = find_rdf_descriptions(xml)
	if #descs == 0 then
		return xml
	end

	local target
	local primary_prefix = ns_decls and ns_decls[1] and ns_decls[1].prefix
	if primary_prefix then
		local needle = "xmlns:" .. primary_prefix .. "="
		for _, desc in ipairs(descs) do
			if xml:sub(desc.open_start, desc.open_end):find(needle, 1, true) then
				target = desc
				break
			end
		end
	end
	if not target then
		for _, desc in ipairs(descs) do
			if not desc.self_closing and desc.close_start then
				target = desc
				break
			end
		end
	end
	target = target or descs[1]

	local missing = {}
	for _, ns in ipairs(ns_decls or {}) do
		if not xmlns_in_scope(xml, target, ns.prefix) then
			missing[#missing + 1] = string.format('\n    xmlns:%s="%s"', ns.prefix, ns.uri)
		end
	end
	local decl_str = table.concat(missing)

	if target.self_closing then
		return xml:sub(1, target.open_end - 2)
			.. decl_str
			.. ">\n"
			.. fragment
			.. "  </rdf:Description>"
			.. xml:sub(target.open_end + 1)
	end
	if target.close_start then
		return xml:sub(1, target.open_end - 1)
			.. decl_str
			.. xml:sub(target.open_end, target.close_start - 1)
			.. fragment
			.. xml:sub(target.close_start)
	end
	return xml
end

-- Surgically update, remove (when value == nil), or insert a scalar RDF property byte-preserving everything else.
local function set_rdf_prop(xml, prefix, local_name, ns_uri, value)
	local tag = prefix .. ":" .. local_name
	local ptag = escape_lua_pat(tag)
	local escaped = value ~= nil and xml_escape(tostring(value)) or nil

	-- 1. Element form: `<prefix:name>...</prefix:name>` or `<prefix:name ...>...</prefix:name>`
	local open_s, open_e = xml:find("<" .. tag .. ">", 1, true)
	if not open_s then
		open_s, open_e = xml:find("<" .. ptag .. "%s[^>]*>")
	end
	if open_s and xml:sub(open_e - 1, open_e) ~= "/>" then
		local close_s, close_e = xml:find("</" .. tag .. ">", open_e + 1, true)
		if close_s then
			if escaped == nil then
				return remove_line_span(xml, open_s, close_e)
			end
			return xml:sub(1, open_e) .. escaped .. xml:sub(close_s)
		end
	end

	-- 2. Self-closing element form: `<prefix:name/>`
	local sc_s, sc_e = xml:find("<" .. ptag .. "%s*/>")
	if sc_s then
		if escaped == nil then
			return remove_line_span(xml, sc_s, sc_e)
		end
		return xml:sub(1, sc_s - 1) .. "<" .. tag .. ">" .. escaped .. "</" .. tag .. ">" .. xml:sub(sc_e + 1)
	end

	-- 3. Attribute form on any `<rdf:Description ...>`
	for _, desc in ipairs(find_rdf_descriptions(xml)) do
		local desc_tag = xml:sub(desc.open_start, desc.open_end)
		local as, ae, lead = desc_tag:find("(%s+)" .. ptag .. '="[^"]*"')
		local q = '"'
		if not as then
			as, ae, lead = desc_tag:find("(%s+)" .. ptag .. "='[^']*'")
			q = "'"
		end
		if as then
			local abs_s, abs_e = desc.open_start + as - 1, desc.open_start + ae - 1
			if escaped == nil then
				return xml:sub(1, abs_s - 1) .. xml:sub(abs_e + 1)
			end
			return xml:sub(1, abs_s - 1) .. lead .. tag .. "=" .. q .. escaped .. q .. xml:sub(abs_e + 1)
		end
	end

	-- 4. Insert missing property when setting a value
	if escaped == nil then
		return xml
	end
	return insert_into_rdf_description(
		xml,
		"   <" .. tag .. ">" .. escaped .. "</" .. tag .. ">\n",
		{ { prefix = prefix, uri = ns_uri } }
	)
end

-- Locate `<rdf:value>` byte span inside `<ast:XMLPackets>...</ast:XMLPackets>`.
-- Returns (val_start, val_end, is_attr) relative to `xml`, or nil if `<ast:XMLPackets>` is absent.
local function find_xmlpackets_value_span(xml)
	local pk_s, pk_e = xml:find("<ast:XMLPackets[^>]*>.-</ast:XMLPackets>")
	if not pk_s then
		return nil
	end
	local block = xml:sub(pk_s, pk_e)
	local vs, ve = block:find("<rdf:value>", 1, true)
	if vs then
		local vc = block:find("</rdf:value>", ve + 1, true)
		if vc then
			return pk_s + ve, pk_s + vc - 2, false
		end
	end
	local as, ae = block:find('%srdf:value="[^"]*"')
	if as then
		local q_start = block:find('"', as, true)
		return pk_s + q_start, pk_s + ae - 2, true
	end
	return nil
end

local function build_embedded_xmp(rating, label_name)
	local props = {}
	if rating ~= nil then
		props[#props + 1] = "   <xmp:Rating>" .. tostring(rating) .. "</xmp:Rating>"
	end
	if label_name and label_name ~= "" then
		props[#props + 1] = "   <xmp:Label>" .. xml_escape(label_name) .. "</xmp:Label>"
	end
	local body = #props > 0 and (table.concat(props, "\n") .. "\n") or ""
	return table.concat({
		'<?xpacket begin="' .. UTF8_BOM .. '" id="W5M0MpCehiHzreSzNTczkc9d"?>',
		'<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">',
		' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
		'  <rdf:Description rdf:about=""',
		'    xmlns:xmp="http://ns.adobe.com/xap/1.0/">',
		body .. "  </rdf:Description>",
		" </rdf:RDF>",
		"</x:xmpmeta>",
		'<?xpacket end="w"?>',
	}, "\n")
end

local function label_name_for(code, cfg)
	local n = tonumber(code)
	if not n or math.floor(n) ~= n or n < 1 or n > 9 then
		return nil
	end
	local labels = cfg and cfg.nksc and cfg.nksc.labels
	if type(labels) == "table" then
		local custom = labels[n] or labels[tostring(n)]
		if type(custom) == "string" and custom ~= "" then
			return custom
		end
	end
	return config.DEFAULTS.nksc.labels[n]
end

local function label_code_from_name(name, cfg)
	if type(name) ~= "string" then
		return nil
	end
	local trimmed = name:match("^%s*(.-)%s*$")
	if trimmed == "" then
		return 0
	end
	local numeric = tonumber(trimmed)
	if numeric and math.floor(numeric) == numeric and numeric >= 0 and numeric <= 9 then
		return numeric
	end
	local lower = trimmed:lower()
	for i = 1, 9 do
		local configured = label_name_for(i, cfg)
		if configured and configured:lower() == lower then
			return i
		end
		local default_name = config.DEFAULTS.nksc.labels[i]
		if default_name and default_name:lower() == lower then
			return i
		end
	end
	return nil
end

local function parse_int_in_range(raw, min_v, max_v)
	local n = tonumber(raw)
	if n and math.floor(n) == n and n >= min_v and n <= max_v then
		return n
	end
	return nil
end

local function sidecar_path_for(photo_path, cfg)
	local dir, name = util.split_dir_name(photo_path)
	local default_def = config.DEFAULTS.rename.sidecar_defs.nksc
	local def = (cfg and cfg.rename and cfg.rename.sidecar_defs and cfg.rename.sidecar_defs.nksc) or default_def
	local subdir = default_def.subdir
	if type(def.subdir) == "string" and def.subdir ~= "" then
		subdir = def.subdir
	end
	local ext = default_def.ext
	if type(def.ext) == "string" and def.ext ~= "" then
		ext = def.ext
	end
	return util.join_path(util.join_path(dir, subdir), name .. "." .. ext)
end

local function build_xmlpackets_block(rating, label_name)
	local b64 = M.base64_encode(build_embedded_xmp(rating, label_name), 76, "&#xA;")
	return table.concat({
		'   <ast:XMLPackets rdf:parseType="Resource">',
		"    <rdf:value>" .. b64 .. "</rdf:value>",
		"    <astype:Type>Binary</astype:Type>",
		"   </ast:XMLPackets>",
	}, "\n")
end

-- Parse NKSC XML into `{ rating = -1..5 | nil, label = 0..9 | nil, label_name = string | nil }`.
function M.parse(xml, cfg)
	if type(xml) ~= "string" or not has_rdf_description(xml) then
		return nil, "Invalid NKSC XML: missing rdf:Description"
	end

	local nine_rating = parse_int_in_range(find_rdf_prop(xml, "nine:Rating"), -1, 5)
		or parse_int_in_range(find_rdf_prop(xml, "mdat:rating"), -1, 5)
	local nine_label = parse_int_in_range(find_rdf_prop(xml, "nine:Label"), 0, 9)
		or parse_int_in_range(find_rdf_prop(xml, "mdat:label"), 0, 9)

	local xmp_rating, xmp_label, xmp_label_str
	local vs, ve = find_xmlpackets_value_span(xml)
	if vs then
		local decoded, decode_err = M.base64_decode(xml:sub(vs, ve))
		if not decoded then
			return nil, "Corrupt ast:XMLPackets Base64: " .. tostring(decode_err)
		end
		xmp_rating = parse_int_in_range(find_rdf_prop(decoded, "xmp:Rating"), -1, 5)
		local raw_label = find_rdf_prop(decoded, "xmp:Label")
		if raw_label then
			local trimmed = raw_label:match("^%s*(.-)%s*$")
			if trimmed ~= "" then
				xmp_label_str = trimmed
				xmp_label = label_code_from_name(trimmed, cfg)
			else
				xmp_label = 0
			end
		end
	end

	local rating
	if xmp_rating and xmp_rating ~= 0 then
		rating = xmp_rating
	elseif nine_rating and nine_rating ~= 0 then
		rating = nine_rating
	else
		rating = xmp_rating or nine_rating
	end

	local label
	if nine_label and nine_label > 0 then
		label = nine_label
	elseif xmp_label and xmp_label > 0 then
		label = xmp_label
	else
		label = nine_label or xmp_label
	end

	local label_name
	if label and label > 0 then
		label_name = xmp_label_str or label_name_for(label, cfg)
	elseif xmp_label_str then
		label_name = xmp_label_str
	end

	return {
		rating = rating,
		label = label,
		label_name = label_name,
	}
end

local function validate_changes(changes)
	if type(changes) ~= "table" or (changes.rating == nil and changes.label == nil) then
		return nil, "Nothing to update (specify rating or label)"
	end
	local rating, label
	if changes.rating ~= nil then
		rating = parse_int_in_range(changes.rating, -1, 5)
		if not rating then
			return nil, "Rating must be an integer from -1 to 5"
		end
	end
	if changes.label ~= nil then
		label = parse_int_in_range(changes.label, 0, 9)
		if not label then
			return nil, "Color label must be an integer from 0 to 9"
		end
	end
	return { rating = rating, label = label }
end

-- Create a minimal valid NX Studio .nksc document from scratch.
function M.create_document(changes, cfg)
	local valid, valid_err = validate_changes(changes)
	if not valid then
		return nil, valid_err
	end
	local rating = valid.rating or 0
	local label = valid.label or 0
	local label_name = label > 0 and label_name_for(label, cfg) or nil
	return table.concat({
		'<?xpacket begin="' .. UTF8_BOM .. '" id="W5M0MpCehiHzreSzNTczkc9d"?>',
		'<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">',
		' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
		'  <rdf:Description rdf:about=""',
		'    xmlns:sdc="' .. NS.sdc .. '"',
		'    xmlns:ast="' .. NS.ast .. '"',
		'    xmlns:astype="' .. NS.astype .. '"',
		'    xmlns:nine="' .. NS.nine .. '">',
		"   <sdc:about>nikon sidecar/1.0</sdc:about>",
		"   <sdc:appname>photography.yazi</sdc:appname>",
		"   <sdc:appversion>1.0</sdc:appversion>",
		build_xmlpackets_block(rating, label_name),
		"   <nine:Label>" .. tostring(label) .. "</nine:Label>",
		"   <nine:Rating>" .. tostring(rating) .. "</nine:Rating>",
		"  </rdf:Description>",
		" </rdf:RDF>",
		"</x:xmpmeta>",
		'<?xpacket end="w"?>',
		"",
	}, "\n")
end

local function patch_xmlpackets(xml, valid, cfg)
	local vs, ve = find_xmlpackets_value_span(xml)
	if vs then
		local decoded, decode_err = M.base64_decode(xml:sub(vs, ve))
		if not decoded or not has_rdf_description(decoded) then
			return nil, "Corrupt ast:XMLPackets payload: " .. tostring(decode_err or "missing rdf:Description")
		end
		if valid.rating ~= nil then
			decoded = set_rdf_prop(decoded, "xmp", "Rating", NS.xmp, valid.rating)
			if find_rdf_prop(decoded, "MicrosoftPhoto:Rating") ~= nil then
				decoded = set_rdf_prop(
					decoded,
					"MicrosoftPhoto",
					"Rating",
					"http://ns.microsoft.com/photo/1.2/",
					MS_RATING_MAP[valid.rating] or 0
				)
			end
		end
		if valid.label ~= nil then
			local label_name = valid.label > 0 and label_name_for(valid.label, cfg) or nil
			decoded = set_rdf_prop(decoded, "xmp", "Label", NS.xmp, label_name)
		end
		local reencoded = M.base64_encode(decoded, 76, "&#xA;")
		return xml:sub(1, vs - 1) .. reencoded .. xml:sub(ve + 1)
	end

	local existing_rating = valid.rating
	if existing_rating == nil then
		existing_rating = parse_int_in_range(find_rdf_prop(xml, "nine:Rating"), -1, 5) or 0
	end
	local existing_label = valid.label
	if existing_label == nil then
		existing_label = parse_int_in_range(find_rdf_prop(xml, "nine:Label"), 0, 9) or 0
	end
	local eff_label_name = existing_label > 0 and label_name_for(existing_label, cfg) or nil
	return insert_into_rdf_description(xml, build_xmlpackets_block(existing_rating, eff_label_name) .. "\n", {
		{ prefix = "ast", uri = NS.ast },
		{ prefix = "astype", uri = NS.astype },
	})
end

-- Surgically patch rating and/or label inside an existing .nksc XML without disturbing edits.
function M.patch(xml, changes, cfg)
	local valid, valid_err = validate_changes(changes)
	if not valid then
		return nil, valid_err
	end
	if type(xml) ~= "string" or not has_rdf_description(xml) then
		return nil, "Invalid NKSC XML: missing rdf:Description"
	end

	local out, patch_err = patch_xmlpackets(xml, valid, cfg)
	if not out then
		return nil, patch_err
	end

	if valid.rating ~= nil then
		out = set_rdf_prop(out, "nine", "Rating", NS.nine, valid.rating)
		if find_rdf_prop(out, "mdat:rating") ~= nil then
			out = set_rdf_prop(out, "mdat", "rating", "http://ns.nikon.com/mdat/1.0/", valid.rating)
		end
	end
	if valid.label ~= nil then
		out = set_rdf_prop(out, "nine", "Label", NS.nine, valid.label)
		if find_rdf_prop(out, "mdat:label") ~= nil then
			out = set_rdf_prop(out, "mdat", "label", "http://ns.nikon.com/mdat/1.0/", valid.label)
		end
	end

	return out
end

function M.format_rating(rating)
	if rating == -1 then
		return "✕ Rejected"
	end
	if type(rating) == "number" and rating >= 1 and rating <= 5 then
		return string.rep("★", rating) .. string.rep("☆", 5 - rating)
	end
	return nil
end

function M.format_label(label, cfg, label_name)
	if type(label) == "number" and label >= 1 and label <= 9 then
		local name = label_name
		if type(name) ~= "string" or name == "" then
			name = label_name_for(label, cfg)
		end
		if name then
			return string.format("[%d %s]", label, name)
		end
		return string.format("[%d]", label)
	end
	if type(label_name) == "string" and label_name ~= "" then
		return "[" .. label_name .. "]"
	end
	return nil
end

local function format_summary(mark, cfg)
	if type(mark) ~= "table" then
		return nil
	end
	local parts = {}
	local r = M.format_rating(mark.rating)
	if r then
		parts[#parts + 1] = r
	end
	local l = M.format_label(mark.label, cfg, mark.label_name)
	if l then
		parts[#parts + 1] = l
	end
	return #parts > 0 and table.concat(parts, " ") or nil
end

local function build_media_sets(cfg)
	return {
		photo = config.to_set(cfg.rename.photo_exts),
		video = config.to_set(cfg.rename.video_exts),
	}
end

local function media_kind(path, media_sets)
	local ext = util.file_ext(path)
	if ext == "" then
		return nil
	end
	if media_sets.photo[ext] then
		return "photo"
	end
	if media_sets.video[ext] then
		return "video"
	end
	return nil
end

-- Fast local NKSC read for preview/spotter/HUD (<1ms, zero subprocesses).
function M.read(photo_path, cfg)
	if type(photo_path) ~= "string" or photo_path == "" then
		return nil
	end
	local raw = util.read_file(sidecar_path_for(photo_path, cfg), "rb")
	if not raw or raw == "" then
		return nil
	end
	local parsed = M.parse(raw, cfg)
	if not parsed then
		return nil
	end
	return parsed
end

local function write_sidecar(photo_path, changes, cfg, media_sets)
	if type(photo_path) ~= "string" or photo_path == "" then
		return nil, "Cannot write NKSC sidecar: missing local file path"
	end
	local _, filename = util.split_dir_name(photo_path)
	local src_cha = fs.cha(Url(photo_path))
	if not src_cha then
		return nil, "Source media file not found: " .. filename
	end
	if src_cha.is_dir then
		return nil, "Cannot write NKSC sidecar for directory: " .. filename
	end
	local kind = media_kind(photo_path, media_sets)
	if not kind then
		return nil, "Unsupported file type for NKSC sidecar: " .. filename
	end
	local valid, valid_err = validate_changes(changes)
	if not valid then
		return nil, valid_err
	end
	if kind == "video" and valid.label ~= nil then
		return nil, "NKSC color labels (0-9) are only supported on photos"
	end

	local sidecar_path = sidecar_path_for(photo_path, cfg)
	local sidecar_dir = util.split_dir_name(sidecar_path)
	local existing_cha = fs.cha(Url(sidecar_path))

	local new_xml, build_err
	if existing_cha then
		if existing_cha.is_dir then
			return nil, "Cannot overwrite NKSC sidecar (path is a directory): " .. sidecar_path
		end
		local existing, read_err = util.read_file(sidecar_path, "rb")
		if not existing then
			return nil, "Refusing to overwrite unreadable NKSC sidecar: " .. tostring(read_err)
		end
		if existing == "" then
			return nil, "Refusing to overwrite existing empty NKSC sidecar: " .. sidecar_path
		end
		new_xml, build_err = M.patch(existing, valid, cfg)
	else
		new_xml, build_err = M.create_document(valid, cfg)
	end
	if not new_xml then
		return nil, build_err
	end

	local dir_url = Url(sidecar_dir)
	local dir_cha = fs.cha(dir_url)
	if dir_cha and not dir_cha.is_dir then
		return nil, "Cannot create NKSC directory (file exists): " .. sidecar_dir
	end
	if not dir_cha then
		local ok_dir, dir_err = fs.create("dir_all", dir_url)
		if not ok_dir then
			return nil, "Failed to create NKSC directory: " .. tostring(dir_err)
		end
	end

	local ok_write, write_err = util.atomic_replace(
		Url(sidecar_path),
		sidecar_path .. ".tmp",
		function(tmp) return fs.write(tmp, new_xml) end
	)
	if not ok_write then
		return nil, "Failed to save NKSC file: " .. tostring(write_err)
	end

	return M.parse(new_xml, cfg), nil
end

-- Atomically write rating/label updates to `<dir>/NKSC_PARAM/<file>.nksc`.
function M.write(photo_path, changes, cfg) return write_sidecar(photo_path, changes, cfg, build_media_sets(cfg)) end

local function label_picker_cands(cfg)
	local cands = { { on = "0", desc = "Clear color label", label = 0 } }
	for i = 1, 9 do
		cands[#cands + 1] = {
			on = tostring(i),
			desc = label_name_for(i, cfg),
			label = i,
		}
	end
	return cands
end

-- Open interactive 0-9 color label picker via `ya.which`. Returns label integer (0..9) or nil if cancelled.
function M.pick_label(cfg)
	local cands = label_picker_cands(cfg)
	local idx = ya.which { cands = cands, silent = false }
	local chosen = idx and cands[idx]
	return chosen and chosen.label or nil
end

local function pick_interactive_mark(cfg)
	local cands = {
		{ on = "1", desc = "Rate ★☆☆☆☆ (1)", rating = 1 },
		{ on = "2", desc = "Rate ★★☆☆☆ (2)", rating = 2 },
		{ on = "3", desc = "Rate ★★★☆☆ (3)", rating = 3 },
		{ on = "4", desc = "Rate ★★★★☆ (4)", rating = 4 },
		{ on = "5", desc = "Rate ★★★★★ (5)", rating = 5 },
		{ on = "0", desc = "Clear rating (0)", rating = 0 },
		{ on = "x", desc = "Mark rejected (-1)", rating = -1 },
		{ on = "c", desc = "Set color label (0-9)...", pick_label = true },
	}
	local idx = ya.which { cands = cands, silent = false }
	local chosen = idx and cands[idx]
	if not chosen then
		return nil
	end
	if chosen.pick_label then
		local label = M.pick_label(cfg)
		return label ~= nil and { label = label } or nil
	end
	return { rating = chosen.rating }
end

local function parse_mark_args(args, cfg)
	if args.rating == nil and args.label == nil then
		return pick_interactive_mark(cfg), nil
	end
	return validate_changes({ rating = args.rating, label = args.label })
end

local function resolve_targets(scope)
	if not scope then
		return nil, "No active Yazi tab.", 0
	end
	if scope.has_selected then
		if #scope.selected == 0 then
			if scope.skipped_nonlocal > 0 then
				return nil, "Selected files are non-local (VFS); NKSC sidecars require local files.", scope.skipped_nonlocal
			end
			return nil, "No regular files in current selection.", 0
		end
		return scope.selected, nil, scope.skipped_nonlocal or 0
	end
	if scope.hovered_path then
		return { scope.hovered_path }, nil, 0
	end
	if scope.hovered_nonlocal then
		return nil, "Cannot write NKSC sidecar for non-local (VFS) file.", 1
	end
	return nil, "No local media file hovered.", 0
end

-- CLI entry for `plugin photography -- mark [--rating=-1..5] [--label=0..9]`.
function M.run(args, cfg, get_scope)
	local targets, target_err, skipped_nonlocal = resolve_targets(get_scope())
	if not targets then
		ya.notify { title = "Photography NKSC", content = target_err, level = "warn", timeout = 4 }
		return
	end

	local changes, arg_err = parse_mark_args(args or {}, cfg)
	if arg_err then
		ya.notify { title = "Photography NKSC", content = arg_err, level = "error", timeout = 4 }
		return
	end
	if not changes then
		return
	end

	local media_sets = build_media_sets(cfg)
	local updated, failed, first_err = 0, 0, nil
	for _, path in ipairs(targets) do
		local ok_mark, write_err = write_sidecar(path, changes, cfg, media_sets)
		if ok_mark then
			updated = updated + 1
		else
			failed = failed + 1
			first_err = first_err or write_err
		end
	end

	if updated > 0 then
		ya.emit("peek", { 0, force = true })
	end

	local summary = format_summary(changes, cfg)
	if not summary then
		if changes.rating == 0 and changes.label == 0 then
			summary = "Rating & label cleared"
		elseif changes.rating == 0 then
			summary = "Rating cleared"
		else
			summary = "Label cleared"
		end
	end
	local skipped_note = ""
	if skipped_nonlocal > 0 then
		skipped_note = string.format(" (%d non-local skipped)", skipped_nonlocal)
	end

	if failed == 0 then
		local unit = updated == 1 and "file" or "files"
		ya.notify {
			title = "Photography NKSC",
			content = string.format("%s (%d %s)%s", summary, updated, unit, skipped_note),
			level = skipped_nonlocal > 0 and "warn" or "info",
			timeout = 3,
		}
	else
		local msg = tostring(first_err)
		if updated > 0 then
			msg = string.format("Updated %d, failed %d%s: %s", updated, failed, skipped_note, msg)
		end
		ya.notify {
			title = "Photography NKSC",
			content = msg,
			level = updated > 0 and "warn" or "error",
			timeout = 5,
		}
	end
end

return M
