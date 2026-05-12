local M = {}

local PREVIEW_ORDER_DEFAULT = { "JpgFromRaw", "PreviewImage", "ThumbnailImage" }
local PREVIEW_ORDER_BY_EXT = {
    rw2 = { "JpgFromRaw2", "JpgFromRaw", "ThumbnailImage" },
}
local JPEG_EXTS = { jpg = true, jpeg = true, jpe = true }

local META_FIELDS = {
    "Model", "LensModel", "ExposureTime", "FNumber", "ISO", "FocalLength", "DateTimeOriginal",
    "Make", "GPSLatitude", "GPSLongitude",
    "Orientation",
    "ImageWidth", "ImageHeight",
}

local FIELDS = {
    { "Make",     "Make" },
    { "Model",    "Model" },
    { "Lens",     "LensModel" },
    { "Shutter",  "ExposureTime" },
    { "Aperture", function(m) return m.FNumber and ("f/" .. m.FNumber) end },
    { "ISO",      "ISO" },
    { "Focal",    "FocalLength" },
    { "Size",     function(m)
        if m.ImageWidth and m.ImageHeight then
            return m.ImageWidth .. "x" .. m.ImageHeight
        end
    end },
    { "Date",     "DateTimeOriginal" },
    { "GPS",      function(m)
        if m.GPSLatitude and m.GPSLongitude then
            return m.GPSLatitude .. ", " .. m.GPSLongitude
        end
    end },
}

local EXIFTOOL_ARGS = { "-j", "-c", "%+.5f", "-Orientation#" }
for _, t in ipairs(META_FIELDS) do
    if t ~= "Orientation" then EXIFTOOL_ARGS[#EXIFTOOL_ARGS + 1] = "-" .. t end
end

local function file_ext(url)
    return (url.ext or ""):lower()
end

local function is_jpeg(url)
    return JPEG_EXTS[file_ext(url)] == true
end

local function meta_url(cache)
    return Url(tostring(cache) .. ".meta")
end

local function preview_tmp_url(cache)
    return Url(tostring(cache) .. ".jpg")
end

local function write_orientation(url, orient)
    orient = tonumber(orient) or 1
    if orient < 2 or orient > 8 then return true end

    local child = Command("exiftool")
        :arg("-overwrite_original")
        :arg("-Orientation#=" .. tostring(orient))
        :arg(tostring(url))
        :stdout(Command.PIPED):stderr(Command.PIPED):spawn()
    if not child then return false end

    local out = child:wait_with_output()
    return out and out.status.success
end

local function extract_preview(url)
    for _, tag in ipairs(PREVIEW_ORDER_BY_EXT[file_ext(url)] or PREVIEW_ORDER_DEFAULT) do
        local child = Command("exiftool")
            :arg("-b"):arg("-" .. tag):arg(tostring(url))
            :stdout(Command.PIPED):stderr(Command.NULL):spawn()
        if child then
            local out = child:wait_with_output()
            if out and out.status.success and out.stdout ~= "" then
                return out.stdout
            end
        end
    end
end

local function read_exif(url)
    local child = Command("exiftool")
        :arg(EXIFTOOL_ARGS):arg(tostring(url))
        :stdout(Command.PIPED):stderr(Command.NULL):spawn()
    if not child then return nil end
    local out = child:wait_with_output()
    if not (out and out.status.success and out.stdout ~= "") then return nil end
    local parsed = ya.json_decode(out.stdout)
    return parsed and parsed[1]
end

local function read_text(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function write_meta(meta, data)
    local out = {}
    for _, t in ipairs(META_FIELDS) do
        local v = data[t]
        if v ~= nil and v ~= "" then out[t] = v end
    end
    fs.write(meta, ya.json_encode(out) .. "\n")
end

local function read_meta(meta)
    local raw = read_text(tostring(meta))
    if not raw then return nil end
    return ya.json_decode(raw)
end

local function precache_image(src, cache)
    if ya.image_precache(src, cache) then return true end
    ya.err("raw-preview: image_precache failed")
    return false
end

local function cache_jpeg(url, cache)
    return precache_image(url, cache)
end

local function cache_raw_preview(url, cache, data)
    local jpeg = extract_preview(url)
    if not jpeg then
        ya.err("raw-preview: no embedded preview in " .. tostring(url))
        return false
    end

    local tmp = preview_tmp_url(cache)
    local ok, err = fs.write(tmp, jpeg)
    if not ok then
        ya.err("raw-preview: cannot write temp: " .. tostring(err))
        return false
    end

    if not write_orientation(tmp, data.Orientation) then
        fs.remove("file", tmp)
        ya.err("raw-preview: cannot write orientation")
        return false
    end

    ok = precache_image(tmp, cache)
    fs.remove("file", tmp)
    return ok
end

local function ensure_image_cache(url, cache, data)
    if is_jpeg(url) then return cache_jpeg(url, cache) end
    return cache_raw_preview(url, cache, data)
end

local function ensure_meta_cache(meta, data)
    write_meta(meta, data)
    return true
end

local function ensure_cache(job, cache)
    local meta = meta_url(cache)
    local need_image = not fs.cha(cache)
    local need_meta = not fs.cha(meta)
    if not (need_image or need_meta) then return true end

    local data = read_exif(job.file.url)
    if not data then
        ya.err("raw-preview: exiftool failed for " .. tostring(job.file.url))
        return false
    end

    if need_image and not ensure_image_cache(job.file.url, cache, data) then return false end
    if need_meta then return ensure_meta_cache(meta, data) end
    return true
end

local function value_of(m, accessor)
    local v = type(accessor) == "function" and accessor(m) or m[accessor]
    if v ~= nil then return tostring(v) end
    return "—"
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

    local meta = meta_url(cache)
    local data = read_meta(meta)
    if data then
        ya.preview_widget(job, meta_widget(data):area(rects[2]))
    end
end

function M:seek(job) end

function M:preload(job)
    local cache = ya.file_cache(job)
    if not cache then return true end
    return ensure_cache(job, cache)
end

return M
