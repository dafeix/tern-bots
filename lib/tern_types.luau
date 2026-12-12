--!strict
-- Structural subset of the injected Tern API used by the standalone-checked modules.
-- The CLI does not load host type declarations; this module supplies types, not a runtime shim.

export type WindowCx = unknown -- Opaque to these modules; forwarded to the caller.
export type Child = {
	write: (self: Child, data: string) -> (),
	kill: (self: Child) -> (),
}
export type TimerHandle = { cancel: (self: TimerHandle) -> () }

export type EditorKey = {
	name: string,
	text: string?,
	alt: boolean?,
	meta: boolean?,
	ctrl: boolean?,
}

export type ProcessResult = { status: number, stdout: string, stderr: string, timed_out: boolean? }
export type ProcessOptions = { timeout_ms: number?, stdin: string? }
type SpawnOptions = { cwd: string?, stdout: ((data: string) -> ())?, exit: (() -> ())? }
type ProcessWait = { next: (self: ProcessWait, callback: (ProcessResult?, string?, WindowCx?) -> ()) -> () }

export type Api = {
	runtime: { os: string },
	base64: { encode: (bytes: string) -> string },
	getenv: (name: string) -> string?,
	plugin: { dir: string, data: string },
	fs: {
		exists: (path: string) -> boolean,
		list: (path: string) -> { string },
		read: (path: string, max_bytes: number?) -> string,
		write: (path: string, text: string) -> (),
		mkdir: (path: string) -> (),
		remove: (path: string) -> (),
	},
	json: {
		encode: (value: any) -> string,
		decode: (text: string) -> any,
		array: (<T>(value: T) -> T) & (() -> { any }),
		null: unknown,
	},
	process: {
		spawn: (argv: { string }, options: SpawnOptions) -> Child,
		run: ((argv: { string }, options: ProcessOptions, callback: (ProcessResult) -> ()) -> ())
			& ((argv: { string }, options: ProcessOptions) -> ProcessWait),
	},
	timer: (ms: number, callback: () -> ()) -> TimerHandle,
	kv: { get: (key: string) -> any },
}

return {}
