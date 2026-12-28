-- Pure path utilities and structured async Command runner for photography.yazi (Yazi >= 26.9.1).
local M = {}

-- Return local filesystem path for a Yazi Url only when backed by the local filesystem
-- (regular path or search result), rejecting remote VFS URLs like sftp:// even though url.path is non-nil.
function M.local_path(url)
	if url and (url.spec.is_regular or url.spec.is_search) then
		return tostring(url.path)
	end
	return nil
end

-- Exact slash-normalized file identity (preserves case on case-sensitive filesystems).
function M.clean_path(path)
	if type(path) ~= "string" then
		return ""
	end
	return (path:gsub("\\", "/"))
end

-- Case-insensitive path key (used only for portable collision checks and case-insensitive indices).
function M.norm_path(path) return M.clean_path(path):lower() end

-- True when an OS/Yazi fs error explicitly represents ENOENT / NotFound.
function M.is_not_found_err(err)
	if err == nil then
		return false
	end
	local msg = tostring(err):lower()
	return msg:find("not found", 1, true) ~= nil
		or msg:find("no such file", 1, true) ~= nil
		or msg:find("cannot find", 1, true) ~= nil
		or msg:find("enoent", 1, true) ~= nil
		or msg:find("os error 2)", 1, true) ~= nil
end

function M.join_path(dir, name)
	if dir == "" or dir == "." then
		return name
	end
	if dir:sub(-1) == "/" or dir:sub(-1) == "\\" then
		return dir .. name
	end
	return dir .. "/" .. name
end

function M.split_dir_name(path)
	local dir, name = path:match("^(.*)[/\\]([^/\\]+)$")
	if not dir then
		return ".", path
	end
	if dir == "" then
		dir = "/"
	end
	return dir, name
end

function M.split_ext(filename)
	local stem, ext = filename:match("^(.*)%.([^%.]+)$")
	if not stem then
		return filename, ""
	end
	return stem, ext
end

function M.with_ext(stem, ext) return (ext and ext ~= "") and (stem .. "." .. ext) or stem end

-- Extract lowercase file extension (without leading dot) from a path or Url.
function M.file_ext(path_or_url)
	local s = tostring(path_or_url or "")
	local ext = s:match("%.([^%./\\]+)$")
	return ext and ext:lower() or ""
end

-- Yazi 26.9.1 exposes fs.write but not fs.read; read small local files via io.open.
-- Returns `(content: string, nil)` on success (including `""` for empty files), or `(nil, err)` on open/read failure.
function M.read_file(path, mode)
	local f, open_err = io.open(path, mode or "r")
	if not f then
		return nil, open_err
	end
	local raw, read_err = f:read("*a")
	f:close()
	if raw == nil then
		return nil, read_err or "read failed"
	end
	return raw, nil
end

function M.commit_temp(tmp, target)
	local ok, err = fs.rename(tmp, target)
	if not ok then
		fs.remove("file", tmp)
		return false, err
	end
	return true, nil
end

-- Atomically produce and commit `target` via a unique sibling temp file, cleaning up on any failure.
function M.atomic_replace(target, tmp_hint, producer)
	local tmp, err = fs.unique("file", Url(tmp_hint))
	if not tmp then
		return false, "Failed to allocate temp file: " .. tostring(err)
	end
	local ok, prod_err = producer(tmp)
	if not ok then
		fs.remove("file", tmp)
		return false, prod_err
	end
	return M.commit_temp(tmp, target)
end

-- Run an external binary via Yazi's async Command API.
-- Returns (output_table?, err_string?, spawn_failed: boolean)
function M.run_cmd(bin, args, allow_nonzero_stdout)
	local output, err = Command(bin):arg(args):output()
	if not output then
		return nil, string.format("Failed to start `%s`: %s", bin, tostring(err)), true
	end
	if not output.status.success then
		if allow_nonzero_stdout and output.stdout ~= "" then
			return output, nil, false
		end
		local detail = output.stderr ~= "" and output.stderr or ("exit code " .. tostring(output.status.code))
		return nil, string.format("`%s` failed: %s", bin, detail), false
	end
	return output, nil, false
end

return M
