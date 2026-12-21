package sys

import win "core:sys/windows"

foreign import job_kernel32 "system:Kernel32.lib"

job_Process :: struct {
	process: win.HANDLE,
	job:     win.HANDLE,
	pid:     u32,
}

job_Spawn :: struct {
	application:  string,
	command_line: string,
	environment:  []u16,
	stdin:        win.HANDLE,
	stdout:       win.HANDLE,
	stderr:       win.HANDLE,
}

@(private = "file")
Basic_Limit_Information :: struct {
	per_process_user_time_limit: i64,
	per_job_user_time_limit:     i64,
	limit_flags:                 u32,
	minimum_working_set_size:    uint,
	maximum_working_set_size:    uint,
	active_process_limit:        u32,
	affinity:                    uint,
	priority_class:              u32,
	scheduling_class:            u32,
}

@(private = "file")
Io_Counters :: struct {
	read_operation_count:  u64,
	write_operation_count: u64,
	other_operation_count: u64,
	read_transfer_count:   u64,
	write_transfer_count:  u64,
	other_transfer_count:  u64,
}

@(private = "file")
Extended_Limit_Information :: struct {
	basic:                     Basic_Limit_Information,
	io:                        Io_Counters,
	process_memory_limit:      uint,
	job_memory_limit:          uint,
	peak_process_memory_used:  uint,
	peak_job_memory_used:      uint,
}

#assert(size_of(Extended_Limit_Information) == 144)

@(private = "file")
Startup_Info_Ex :: struct {
	startup:        win.STARTUPINFOW,
	attribute_list: rawptr,
}

@(private = "file")
EXTENDED_LIMIT_INFORMATION_CLASS :: 9

@(private = "file")
LIMIT_DIE_ON_UNHANDLED_EXCEPTION :: 0x0400

@(private = "file")
LIMIT_KILL_ON_JOB_CLOSE :: 0x2000

@(private = "file")
ATTRIBUTE_HANDLE_LIST :: 0x00020002

@(private = "file")
@(default_calling_convention = "system")
foreign job_kernel32 {
	CreateJobObjectW :: proc(attributes: ^win.SECURITY_ATTRIBUTES, name: win.LPCWSTR) -> win.HANDLE ---
	SetInformationJobObject :: proc(job: win.HANDLE, class: i32, info: rawptr, length: u32) -> win.BOOL ---
	QueryInformationJobObject :: proc(job: win.HANDLE, class: i32, info: rawptr, length: u32, returned: ^u32) -> win.BOOL ---
	AssignProcessToJobObject :: proc(job: win.HANDLE, process: win.HANDLE) -> win.BOOL ---
	IsProcessInJob :: proc(process: win.HANDLE, job: win.HANDLE, result: ^win.BOOL) -> win.BOOL ---
	InitializeProcThreadAttributeList :: proc(list: rawptr, count: u32, flags: u32, size: ^uint) -> win.BOOL ---
	UpdateProcThreadAttribute :: proc(list: rawptr, flags: u32, attribute: uint, value: rawptr, size: uint, previous: rawptr, returned: ^uint) -> win.BOOL ---
	DeleteProcThreadAttributeList :: proc(list: rawptr) ---
}

job_create_kill_on_close :: proc() -> (job: win.HANDLE, ok: bool) {
	job = CreateJobObjectW(nil, nil)
	if job == nil do return nil, false
	limits := Extended_Limit_Information {
		basic = {limit_flags = LIMIT_KILL_ON_JOB_CLOSE | LIMIT_DIE_ON_UNHANDLED_EXCEPTION},
	}
	if !SetInformationJobObject(job, EXTENDED_LIMIT_INFORMATION_CLASS, &limits, size_of(limits)) {
		win.CloseHandle(job)
		return nil, false
	}
	return job, true
}

job_kills_on_close :: proc(job: win.HANDLE) -> bool {
	limits: Extended_Limit_Information
	if !QueryInformationJobObject(job, EXTENDED_LIMIT_INFORMATION_CLASS, &limits, size_of(limits), nil) do return false
	return limits.basic.limit_flags & LIMIT_KILL_ON_JOB_CLOSE != 0
}

job_holds :: proc(job: win.HANDLE, process: win.HANDLE) -> bool {
	inside: win.BOOL
	return bool(IsProcessInJob(process, job, &inside)) && bool(inside)
}

job_spawn :: proc(spec: job_Spawn) -> (child: job_Process, error: win.DWORD) {
	inherited := [3]win.HANDLE{spec.stdin, spec.stdout, spec.stderr}
	count: uint = spec.stderr == spec.stdout ? 2 : 3
	size: uint
	InitializeProcThreadAttributeList(nil, 1, 0, &size)
	list_memory := make([]u8, size, context.temp_allocator)
	list := raw_data(list_memory)
	if !InitializeProcThreadAttributeList(list, 1, 0, &size) do return {}, win.GetLastError()
	defer DeleteProcThreadAttributeList(list)
	if !UpdateProcThreadAttribute(list, 0, ATTRIBUTE_HANDLE_LIST, &inherited[0], count * size_of(win.HANDLE), nil, nil) {
		return {}, win.GetLastError()
	}

	info := Startup_Info_Ex {
		startup = {
			cb = size_of(Startup_Info_Ex),
			dwFlags = win.STARTF_USESTDHANDLES,
			hStdInput = spec.stdin,
			hStdOutput = spec.stdout,
			hStdError = spec.stderr,
		},
		attribute_list = list,
	}
	application := win.utf8_to_wstring(spec.application, context.temp_allocator)
	command_line := win.utf8_to_wstring(spec.command_line, context.temp_allocator)
	environment: rawptr = len(spec.environment) > 0 ? raw_data(spec.environment) : nil
	flags: u32 = win.CREATE_NO_WINDOW | win.CREATE_SUSPENDED | win.EXTENDED_STARTUPINFO_PRESENT | win.CREATE_UNICODE_ENVIRONMENT
	created: win.PROCESS_INFORMATION
	if !win.CreateProcessW(application, command_line, nil, nil, true, flags, environment, nil, &info.startup, &created) {
		return {}, win.GetLastError()
	}
	defer win.CloseHandle(created.hThread)

	child = {process = created.hProcess, pid = created.dwProcessId}
	if job, made := job_create_kill_on_close(); made {
		if AssignProcessToJobObject(job, created.hProcess) {
			child.job = job
		} else {
			win.CloseHandle(job)
		}
	}
	win.ResumeThread(created.hThread)
	return child, 0
}

job_release :: proc(child: ^job_Process) {
	win.CloseHandle(child.job)
	win.CloseHandle(child.process)
	child^ = {}
}
