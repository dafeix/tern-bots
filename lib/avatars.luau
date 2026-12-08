--!strict
-- Avatar helpers for Tern Bots: load image bytes into BlockCx blobs and pick macOS image files.

local bots = require("./bots")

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
function avatars.load_blob(cx: BlockCx, meta: bots.BotMeta): string?
	if not meta.avatar_file or not meta.avatar_mime then
		return nil
	end
	local ok, raw = pcall(tern.fs.read, meta.avatar_file, MAX_BYTES)
	if not ok or type(raw) ~= "string" or #raw == 0 then
		return nil
	end
	local ok2, blob_id = pcall(function()
		return cx:blob(raw, meta.avatar_mime :: string)
	end)
	if ok2 and type(blob_id) == "string" and blob_id ~= "" then
		return blob_id
	end
	return nil
end

function avatars.import_image_file(name: string, src_path: string): (boolean, string?)
	if not bots.is_bot(name) then
		return false, "Bot not found"
	end
	local mime = bots.mime_for_ext(src_path)
	if not mime then
		return false, "Unsupported image format (use png/jpg/webp/gif/svg)"
	end
	local ok, raw = pcall(tern.fs.read, src_path, MAX_BYTES)
	if not ok or type(raw) ~= "string" or #raw == 0 then
		return false, "Failed to read image (max 2 MB)"
	end
	bots.clear_avatar_files(name)
	local ext = bots.ext_for_mime(mime)
	local filename = "avatar." .. ext
	local dest = bots.dir(name) .. "/" .. filename
	tern.fs.write(dest, raw)
	bots.write_json(name, {
		avatarFile = filename,
		icon = tern.json.null,
		avatarBlob = tern.json.null,
	})
	return true, nil
end

function avatars.pick_image_macos(on_done: (path: string?, err: string?) -> ())
	local script = 'POSIX path of (choose file of type {"public.png", "public.jpeg", "com.compuserve.gif", "org.webp.webp", "public.svg-image", "public.image"} with prompt "Choose bot avatar image")'
	tern.process.run({ "/usr/bin/osascript", "-e", script }, { timeout_ms = 60000 }):next(function(res, err)
		if err then
			on_done(nil, tostring(err))
			return
		end
		if not res or res.code ~= 0 then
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

return avatars
