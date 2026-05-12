local M = {}

local DEFAULT_PROFILE = {
    { "-b", "-JpgFromRaw" },
    { "-b", "-PreviewImage" },
    { "-b", "-ThumbnailImage" },
}

local PROFILES = {
    nef = DEFAULT_PROFILE,
    dng = DEFAULT_PROFILE,
    rw2 = {
        { "-b", "-JpgFromRaw2" },
        { "-b", "-JpgFromRaw" },
        { "-b", "-ThumbnailImage" },
    },
}

-- append-only; old .meta caches are tab-delimited positional data keyed by this index
local META_TAGS = {
    "Model", "LensModel", "ExposureTime", "FNumber", "ISO", "FocalLength", "DateTimeOriginal",
    "Make", "GPSLatitude", "GPSLongitude",
}

local META_ARGS = { "-T", "-f", "-c", "%+.5f" }
for _, t in ipairs(META_TAGS) do META_ARGS[#META_ARGS + 1] = "-" .. t end

local FIELDS = {
    { "Make",     "Make" },
    { "Model",    "Model" },
    { "Lens",     "LensModel" },
    { "Shutter",  "ExposureTime" },
    { "Aperture", function(m) return m.FNumber and ("f/" .. m.FNumber) end },
    { "ISO",      "ISO" },
    { "Focal",    "FocalLength" },
    { "Date",     "DateTimeOriginal" },
    { "GPS",      function(m)
        if m.GPSLatitude and m.GPSLongitude then
            return m.GPSLatitude .. ", " .. m.GPSLongitude
        end
    end },
}

local function profile_for(url)
    local p = PROFILES[(url.ext or ""):lower()]
    if p then return p end
    return DEFAULT_PROFILE
end

local function run_exiftool(args, url)
    local child = Command("exiftool")
        :arg(args)
        :arg(tostring(url))
        :stdout(Command.PIPED)
        :stderr(Command.PIPED)
        :spawn()
    if not child then return nil end

    local out = child:wait_with_output()
    if out and out.status.success and out.stdout ~= "" then
        return out.stdout
    end
    return nil
end

local function extract_meta(url)
    return run_exiftool(META_ARGS, url)
end

local function meta_url(cache) return Url(tostring(cache) .. ".meta") end

local function ensure_cache(job, cache)
    local meta = meta_url(cache)

    if not fs.cha(cache) then
        local data
        for _, args in ipairs(profile_for(job.file.url)) do
            data = run_exiftool(args, job.file.url)
            if data then break end
        end
        if not data then
            ya.err("raw-preview: no embedded preview found in " .. tostring(job.file.url))
            return false
        end

        local tmp = Url(tostring(cache) .. ".raw")
        local ok, err = fs.write(tmp, data)
        if not ok then
            ya.err("raw-preview: cannot write temp: " .. tostring(err))
            return false
        end

        ok = ya.image_precache(tmp, cache)
        fs.remove("file", tmp)
        if not ok then
            ya.err("raw-preview: image_precache failed")
            return false
        end
    end

    if not fs.cha(meta) then
        local raw = extract_meta(job.file.url)
        if raw then fs.write(meta, raw) end
    end

    return true
end

local function read_text(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function parse_meta(raw)
    local fields, i = {}, 1
    for field in (raw .. "\t"):gmatch("([^\t]*)\t") do
        local key = META_TAGS[i]
        if key and field ~= "-" then fields[key] = field end
        i = i + 1
    end
    return fields
end

local function value_of(m, accessor)
    local v = type(accessor) == "function" and accessor(m) or m[accessor]
    return v or "—"
end

local function meta_widget(m)
    local lines = {}
    for i, f in ipairs(FIELDS) do
        lines[i] = ui.Line {
            ui.Span(string.format("%-10s", f[1])):dim(),
            ui.Span(value_of(m, f[2])),
        }
    end
    return ui.Text(lines)
end

function M:peek(job)
    local cache = ya.file_cache(job)
    if not cache then return end
    if not ensure_cache(job, cache) then return end

    local rects = ui.Layout()
        :direction(ui.Layout.VERTICAL)
        :constraints({ ui.Constraint.Min(0), ui.Constraint.Length(#FIELDS) })
        :split(job.area)

    ya.image_show(cache, rects[1])

    local raw = read_text(tostring(meta_url(cache)))
    if raw then
        ya.preview_widget(job, meta_widget(parse_meta(raw)):area(rects[2]))
    end
end

function M:seek(job) end

function M:preload(job)
    local cache = ya.file_cache(job)
    if not cache then return true end
    return ensure_cache(job, cache)
end

return M
