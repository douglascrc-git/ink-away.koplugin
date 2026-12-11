--[[
A helper that waits for the panel, for a Kindle Scribe (an experiment, see the
box_seq setting in ink/perfprobe.lua).

The Scribe's panel leaves an outline on the screen when the update that wipes
it arrives before the one that drew it has finished. Waiting for each update
to finish keeps the screen clean, but the wait (some 70 to 350 ms) held
KOReader, and with the pen sending 300 points a second its frames were lost
meanwhile: the pen seemed to lift by itself. So the waiting is done here, in a
second process forked from KOReader: it is sent the marker of an update, asks
the driver to tell it when that update is done, and answers. KOReader makes
every update itself and goes on reading the pen; it only asks whether the last
one has been shown yet (see seqTick in ink/view/display.lua).

Modelled on ink/elipsaworker.lua, which makes the Elipsa's updates the same way.
]]
local PanelWait = {}

-- Start the helper for `screen` (KOReader's framebuffer). Returns its side of
-- the channel { send, poll, close }, or nil and why.
function PanelWait.start(screen)
    if type(screen.mech_wait_update_complete) ~= "function" then return nil, "no wait call" end
    local ffi = require("ffi")
    require("ffi/posix_h")
    local util = require("ffi/util")
    local C = ffi.C
    ffi.cdef[[
        int socketpair(int domain, int type, int protocol, int sv[2]);
        int shutdown(int sockfd, int how);
        int getppid(void);
    ]]
    local MSG_NOSIGNAL, MSG_DONTWAIT = 0x4000, 0x40   -- (Linux values; KOReader does not name them)
    local sockets = ffi.new("int[2]")
    if C.socketpair(C.AF_UNIX, C.SOCK_SEQPACKET + C.SOCK_CLOEXEC, 0, sockets) ~= 0 then
        return nil, "socketpair failed"
    end
    local parent, child = tonumber(sockets[0]), tonumber(sockets[1])
    local parent_pid = C.getpid()
    local started, pid, err = pcall(util.runInSubProcess, function()
        C.close(parent)
        -- (the fork helper gives background jobs batch scheduling and nice +5;
        -- this one must answer promptly)
        local param = ffi.new("struct sched_param")
        C.sched_setscheduler(0, 0, param) -- SCHED_OTHER
        C.setpriority(C.PRIO_PROCESS, 0, 0)
        local msg, reply = ffi.new("uint32_t[1]"), ffi.new("uint32_t[1]")
        local incoming = ffi.new("struct pollfd[1]")
        incoming[0].fd, incoming[0].events = child, C.POLLIN
        pcall(function()
            while true do
                if C.getppid() ~= parent_pid then break end
                local ready = C.poll(incoming, 1, 1000)
                if ready < 0 and ffi.errno() ~= C.EINTR then break end
                if ready > 0 then
                    local n = C.recv(child, msg, ffi.sizeof(msg), MSG_DONTWAIT)
                    if n >= 0 or ffi.errno() ~= C.EINTR then
                        if n ~= ffi.sizeof(msg) or msg[0] == 0 then break end
                        local ok, r = pcall(screen.mech_wait_update_complete, screen, tonumber(msg[0]))
                        reply[0] = (ok and r ~= -1) and 1 or 2
                        if C.send(child, reply, ffi.sizeof(reply), MSG_NOSIGNAL) ~= ffi.sizeof(reply) then break end
                    end
                end
            end
        end)
        C.close(child)
    end)
    C.close(child)
    if not started or not pid then
        C.close(parent)
        return nil, started and err or pid
    end

    local msg, reply = ffi.new("uint32_t[1]"), ffi.new("uint32_t[1]")
    local pollfd = ffi.new("struct pollfd[1]")
    pollfd[0].fd, pollfd[0].events = parent, C.POLLIN
    local transport = {}

    -- Ask for word when the update with this marker is done. One at a time.
    function transport:send(marker)
        msg[0] = marker
        return C.send(parent, msg, ffi.sizeof(msg), MSG_NOSIGNAL + MSG_DONTWAIT) == ffi.sizeof(msg)
    end

    -- nil: not done yet; false: the helper failed; 1: done; 2: the driver refused the wait.
    function transport:poll()
        local n = C.poll(pollfd, 1, 0)
        if n == 0 then return nil end
        if n < 0 then
            if ffi.errno() == C.EINTR then return nil end
            return false
        end
        if C.recv(parent, reply, ffi.sizeof(reply), MSG_DONTWAIT) ~= ffi.sizeof(reply) then return false end
        return tonumber(reply[0])
    end

    function transport:close()
        C.shutdown(parent, 2) -- EOF even if another subprocess inherited our fd
        C.close(parent)
        util.terminateSubProcess(pid)
        util.isSubProcessDone(pid, true)
    end
    return transport
end

return PanelWait
