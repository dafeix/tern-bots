--!strict
-- Avatar helpers for Tern Bots: load image bytes into BlockCx blobs and pick local image files.

local bots = require("./bots")
local platform = require("./platform")
local tern_types = require("./tern_types")
local tern: tern_types.Api = tern

type AvatarImage = { avatar_file: string?, avatar_mime: string? }

type BlobContext = { blob: (self: BlobContext, bytes: string, mime: string) -> string }

local avatars = {}

avatars.ICON_CHOICES = {
	"sparkle",
	"user",
	"terminal",
	"code",
	"wand",
	"flame",
	"star",
	"heart",
	"bolt",
	"shield",
	"eye",
	"compass",
	"lightbulb",
	"globe",
	"puzzle",
	"layers",
	"database",
	"server",
	"tag",
	"bookmark",
	"flag",
	"rocket",
	"cpu",
	"bug",
}

local MAX_BYTES = 2 * 1024 * 1024

-- Cache sha256 blobs per bot+file mtime/size-less key inside a block VM.
function avatars.load_blob(cx: BlobContext, meta: AvatarImage): string?
	if not meta.avatar_file or not meta.avatar_mime then return nil end
	local ok, raw = pcall(tern.fs.read, meta.avatar_file, MAX_BYTES)
	if not ok or type(raw) ~= "string" or #raw == 0 then return nil end
	local ok2, blob_id = pcall(function() return cx:blob(raw, meta.avatar_mime :: string) end)
	if ok2 and type(blob_id) == "string" and blob_id ~= "" then return blob_id end
	return nil
end

function avatars.import_image_file(name: string, src_path: string): (boolean, string?)
	if not bots.is_bot(name) then return false, "Bot not found" end
	local mime = bots.mime_for_ext(src_path)
	if not mime then return false, "Unsupported image format (use png/jpg/webp/gif/svg)" end
	local ok, raw = pcall(tern.fs.read, src_path, MAX_BYTES)
	if not ok or type(raw) ~= "string" or #raw == 0 then return false, "Failed to read image (max 2 MB)" end
	local ext = bots.ext_for_mime(mime)
	-- New file under a fresh name, then point bot.json at it, then drop the old ones, so a failed
	-- image write or metadata write keeps a working avatar (see bots.write_json's journal).
	local dir = bots.dir(name)
	local filename, path = "", ""
	for _ = 1, 20 do
		filename = "avatar-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)) .. "." .. ext
		path = dir .. "/" .. filename
		if not tern.fs.exists(path) then break end
		filename = ""
	end
	if filename == "" then return false, "Failed to save image: no free file name" end
	local wrote, werr = pcall(function() tern.fs.write(path, raw) end)
	if not wrote then
		pcall(tern.fs.remove, path)
		return false, "Failed to save image: " .. tostring(werr)
	end
	local switched, serr = pcall(
		function()
			return bots.write_json(name, {
				avatarFile = filename,
				icon = tern.json.null,
				avatarBlob = tern.json.null,
			})
		end
	)
	if not switched or serr ~= true then
		-- A cut-short bot.json reads back from the journal, which may already name the new file.
		if bots.read_json(name).avatarFile ~= filename then pcall(tern.fs.remove, path) end
		return false,
			"Failed to save avatar settings: " .. tostring(if switched then "metadata not encodable" else serr)
	end
	bots.clear_avatar_files(name, filename)
	return true, nil
end

function avatars.pick_image_macos(on_done: (path: string?, err: string?) -> ())
	local script =
		'POSIX path of (choose file of type {"public.png", "public.jpeg", "com.compuserve.gif", "org.webp.webp", "public.svg-image", "public.image"} with prompt "Choose bot avatar image")'
	tern.process.run({ "/usr/bin/osascript", "-e", script }, { timeout_ms = 60000 }):next(function(res, err)
		if err then
			on_done(nil, tostring(err))
			return
		end
		if not res or res.status ~= 0 then
			local stderr = if res and type(res.stderr) == "string" then res.stderr else ""
			if string.find(stderr, "%-128") or string.find(string.lower(stderr), "cancel") then
				on_done(nil, nil)
			else
				on_done(nil, if stderr ~= "" then stderr else "File picker cancelled")
			end
			return
		end
		local path = string.gsub(res.stdout or "", "[\r\n]+$", "")
		if path == "" then
			on_done(nil, nil)
			return
		end
		on_done(path, nil)
	end)
end

function avatars.pick_image(on_done: (path: string?, err: string?) -> ())
	if not platform.windows then
		avatars.pick_image_macos(on_done)
		return
	end
	local script = [[
Add-Type -AssemblyName System.Windows.Forms
$picker = New-Object System.Windows.Forms.OpenFileDialog
try {
    $picker.Title = 'Choose bot avatar image'
    $picker.Filter = 'Images|*.png;*.jpg;*.jpeg;*.webp;*.gif;*.svg'
    if ($picker.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        [Console]::WriteLine($picker.FileName)
    }
} finally { $picker.Dispose() }
]]
	local started, problem = pcall(function()
		tern.process.run(platform.powershell(script), { timeout_ms = 60000 }, function(res)
			if res.status ~= 0 or res.timed_out then
				local err = string.gsub(res.stderr, "%s+$", "")
				on_done(nil, if err ~= "" then err else "打开头像选择器失败或超时")
			else
				local path = string.gsub(res.stdout, "[\r\n]+$", "")
				on_done(if path ~= "" then path else nil, nil)
			end
		end)
	end)
	if not started then on_done(nil, tostring(problem)) end
end

return avatars
