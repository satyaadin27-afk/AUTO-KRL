-- KRL Auto Drive (Final) untuk Delta Executor — by Shiryuzhu
-- Mulai dalam mode DRY: hanya menampilkan keputusan, tidak mengklik.

local env = (getgenv and getgenv()) or _G
if env.KRLAuto then pcall(env.KRLAuto.Destroy) end

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local pg = Players.LocalPlayer:WaitForChild("PlayerGui")
local VIM
pcall(function() VIM = game:GetService("VirtualInputManager") end)

local CFG = {
	LIMIT_CUT = 0.5,      -- km/h di bawah batas atas, daya mulai dilepas
	STOP_RED = false,     -- true = sinyal merah ikut menghentikan kereta
	CLOSE_WAIT = 5,       -- detik setelah pintu tertutup sebelum lepas rem
	HORN_HOLD = 1.0,      -- detik tombol klakson ditahan
	HORN_DIST = 10,       -- m, jarak kartu 8K Whistle saat klakson dibunyikan
	DECEL = 0.5,          -- m/s^2, kecilkan agar mengerem lebih awal
	STOP_MARGIN = 0,      -- m sebelum Max Stop Marker
	SIGNAL_MARGIN = 8,    -- m sebelum sinyal merah
	YELLOW_LIMIT = 40,    -- km/h saat sinyal kuning
	STATION_DIST = 250,   -- m, mulai merayap dari jarak ini ke stasiun
	STATION_SPEED = 25,   -- km/h sambil mencari Stop Marker
	LIMIT_BONUS = 5,      -- toleransi di atas LIMIT (35 aman, 36 melanggar)
	UNDER_BAND = 4,
	OVER_BAND = 2,
	DOOR_MIN = 5,         -- detik minimal pintu terbuka
	SLOW_DOWN = true,     -- rem saat batas kecepatan turun / kecepatan melebihi
	HOLD_BRAKE = 5,
	TICK = 0.2,
	MIN_CHANGE_GAP = 0.5,
	NOTCH_DECEL = 0.12,   -- perkiraan m/s^2 per notch rem (kebablasan: kecilkan)
	BRAKE_LAG = 0.8,      -- detik jeda rem mulai bekerja
	START_BRAKE = 0.35,   -- m/s^2, mulai mengerem saat butuh sebesar ini
}

local HttpService = game:GetService("HttpService")
local CFG_FILE = "KRLAuto_config.json"

-- { kunci, nama di menu, minimum, maksimum } ; tanpa angka = pilihan ya/tidak
local ITEMS = {
	{ "LIMIT_BONUS", "Bonus limit (km/h)", 0, 10 },
	{ "LIMIT_CUT", "Lepas daya sebelum batas", 0, 5 },
	{ "HORN_DIST", "Jarak klakson (m)", 0, 1000 },
	{ "HORN_HOLD", "Lama klakson (dtk)", 0.1, 5 },
	{ "DOOR_MIN", "Pintu terbuka min (dtk)", 0, 120 },
	{ "CLOSE_WAIT", "Jeda tutup-jalan (dtk)", 0, 60 },
	{ "DECEL", "Rencana perlambatan", 0.1, 1.5 },
	{ "NOTCH_DECEL", "Kekuatan per notch rem", 0.03, 0.5 },
	{ "START_BRAKE", "Ambang mulai rem", 0.1, 1.2 },
	{ "BRAKE_LAG", "Jeda rem (dtk)", 0, 3 },
	{ "STOP_MARGIN", "Berhenti sebelum 10G (m)", 0, 20 },
	{ "HOLD_BRAKE", "Notch rem saat berhenti", 1, 8 },
	{ "MIN_CHANGE_GAP", "Jeda ganti tuas (dtk)", 0.2, 3 },
	{ "SLOW_DOWN", "Rem turunkan kecepatan" },
	{ "STOP_RED", "Berhenti di sinyal merah" },
	{ "SIGNAL_MARGIN", "Jarak sebelum merah (m)", 0, 100 },
}

local DEFAULTS = table.clone(CFG)

local function setCfg(item, value)
	local key, lo, hi = item[1], item[3], item[4]
	if not lo then
		if type(value) == "boolean" then CFG[key] = value end
		return
	end
	value = tonumber((tostring(value):gsub(",", ".")))
	if not value or value ~= value then return end
	value = math.clamp(value, lo, hi)
	if key == "HOLD_BRAKE" then value = math.floor(value + 0.5) end
	CFG[key] = value
end

pcall(function()
	if isfile and isfile(CFG_FILE) then
		local saved = HttpService:JSONDecode(readfile(CFG_FILE))
		for _, item in ipairs(ITEMS) do
			if saved[item[1]] ~= nil then setCfg(item, saved[item[1]]) end
		end
	end
end)

local function saveCfg()
	pcall(function()
		if writefile then writefile(CFG_FILE, HttpService:JSONEncode(CFG)) end
	end)
end

local enabled, dry, alive = false, true, true
local mode = (UIS.TouchEnabled and not UIS.KeyboardEnabled) and "touch" or "mouse"
local curPower, curBrake
local phase, phaseT, departing, lastChange = "RUN", 0, false, 0
local ctl = { P = {}, B = {} }
local lastAction = "-"
local lastSync = 0
local cardLimit
local gui, statusLbl, btnOn, btnDry, btnMode

-- ===== util =====
local function tx(o)
	return (o.Text:gsub("<[^>]+>", ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function shown(o)
	local cur = o
	while cur and cur ~= pg do
		if cur:IsA("GuiObject") and not cur.Visible then return false end
		if cur:IsA("ScreenGui") and not cur.Enabled then return false end
		cur = cur.Parent
	end
	return true
end

local function center(o)
	return o.AbsolutePosition + o.AbsoluteSize / 2
end

local function parseDist(s)
	local v, unit = s:lower():gsub(",", "."):match("^%s*(%-?[%d%.]+)%s*(k?m)$")
	v = tonumber(v)
	if not v then return nil end
	return unit == "km" and v * 1000 or v
end

local function num(s) return tonumber(s:match("^(%d+)$")) end
local function signNum(s) return tonumber(s:match("^(%d+)$") or s:match("^(%d+)%s*km/h$")) end

-- cari lampu sinyal yang menyala di sekitar label kode sinyal (mis. B210)
local function signalColor(anchor)
	local card = anchor.Parent
	for _ = 1, 4 do
		if not card or card == pg or not card:IsA("GuiObject") then break end
		local white = {} -- lampu putih sinyal langsir
		for _, o in ipairs(card:GetDescendants()) do
			if o:IsA("GuiObject") and not o:IsA("TextLabel") and not o:IsA("TextButton") and shown(o) then
				local s = o.AbsoluteSize
				if s.X > 4 and s.X < 40 and math.abs(s.X - s.Y) < 3 then
					local c, tr
					if o:IsA("ImageLabel") or o:IsA("ImageButton") then
						c, tr = o.ImageColor3, o.ImageTransparency
					else
						c, tr = o.BackgroundColor3, o.BackgroundTransparency
					end
					if tr < 0.5 then
						if c.R > 0.9 and c.G > 0.9 and c.B > 0.9 and o:FindFirstChildOfClass("UICorner") then
							white[#white + 1] = center(o)
						end
						if c.R > 0.7 and c.G < 0.4 and c.B < 0.4 then return "MERAH" end
						if c.R > 0.7 and c.G > 0.55 and c.B < 0.4 then return "KUNING" end
						if c.G > 0.7 and c.R < 0.65 and c.B < 0.6 then return "HIJAU" end
					end
				end
			end
		end
		if #white > 0 then return "PUTIH" end -- sinyal langsir: boleh jalan
		card = card.Parent
	end
	return "?"
end

-- ===== klik =====
-- kotak tuas ada di kanan teks P1/B1/N, pada baris yang sama
local function pickTarget(label)
	local lc, lx = center(label).Y, label.AbsolutePosition.X
	local cur = label.Parent
	for _ = 1, 2 do
		if not cur or cur == pg then break end
		local best, bs
		for _, o in ipairs(cur:GetDescendants()) do
			if o ~= label and o:IsA("GuiObject") and shown(o)
				and o.AbsoluteSize.X > 12 and o.AbsoluteSize.X < 120 and o.AbsoluteSize.Y < 60
				and not ((o:IsA("TextLabel") or o:IsA("TextButton")) and o.Text ~= "") then
				local dx = o.AbsolutePosition.X - lx
				if dx >= 0 and dx < 80 and math.abs(center(o).Y - lc) <= label.AbsoluteSize.Y / 2 + 2 then
					local s = dx - (o:IsA("GuiButton") and 1000 or 0)
					if not bs or s < bs then best, bs = o, s end
				end
			end
		end
		if best then return best end
		cur = cur.Parent
	end
	return label
end

local function fire(signal, ...)
	local n = 0
	if getconnections then
		for _, c in ipairs(getconnections(signal)) do
			local args = table.pack(...)
			if pcall(function()
				if c.Fire then c:Fire(table.unpack(args, 1, args.n))
				else c.Function(table.unpack(args, 1, args.n)) end
			end) then n += 1 end
		end
	elseif firesignal and pcall(firesignal, signal, ...) then
		n = 1
	end
	return n
end

local tapOff -- selisih koordinat tap terhadap koordinat GUI

local function rawTap(x, y, hold, id)
	if mode == "touch" then
		VIM:SendTouchEvent(id or 7, 0, x, y)
		task.wait(hold or 0.06)
		VIM:SendTouchEvent(id or 7, 2, x, y)
	else
		VIM:SendMouseButtonEvent(x, y, 0, true, game, 0)
		task.wait(hold or 0.05)
		VIM:SendMouseButtonEvent(x, y, 0, false, game, 0)
	end
end

-- tap sekali di lapisan transparan, ukur di mana tap itu benar-benar jatuh
local function calibrate()
	if not VIM then return false end
	local sg = Instance.new("ScreenGui")
	sg.DisplayOrder = 100000
	sg.IgnoreGuiInset = true
	pcall(function() sg.ScreenInsets = Enum.ScreenInsets.None end)
	local shield = Instance.new("TextButton")
	shield.Size = UDim2.fromScale(1, 1)
	shield.BackgroundTransparency = 1
	shield.Text = ""
	shield.Parent = sg
	sg.Parent = gui.Parent
	task.wait(0.1)
	local sent = workspace.CurrentCamera.ViewportSize / 2
	local got
	local con = UIS.InputBegan:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1 then
			got = Vector2.new(i.Position.X, i.Position.Y)
		end
	end)
	pcall(rawTap, sent.X, sent.Y)
	task.wait(0.2)
	con:Disconnect()
	sg:Destroy()
	if got then tapOff = sent - got end
	return got ~= nil
end

local function click(target)
	local c = center(target)

	if mode ~= "handler" then
		if not VIM or (not tapOff and not calibrate()) then return false end
		local p = c + tapOff
		return (pcall(rawTap, p.X, p.Y))
	end

	local function input(state)
		return {
			UserInputType = Enum.UserInputType.Touch, UserInputState = state,
			Position = Vector3.new(c.X, c.Y, 0), Delta = Vector3.zero, KeyCode = Enum.KeyCode.Unknown,
		}
	end
	local n = fire(target.InputBegan, input(Enum.UserInputState.Begin), false)
	if target:IsA("GuiButton") then n += fire(target.MouseButton1Down, c.X, c.Y) end
	task.wait(0.05)
	n += fire(target.InputEnded, input(Enum.UserInputState.End), false)
	if target:IsA("GuiButton") then
		n += fire(target.MouseButton1Up, c.X, c.Y)
		n += fire(target.MouseButton1Click)
		n += fire(target.Activated, input(Enum.UserInputState.End), 1)
	end
	return n > 0
end

local function press(kind, n)
	local lbl
	if kind == "P" then lbl = ctl.P[n]
	elseif kind == "B" then lbl = ctl.B[n]
	elseif kind == "EB" then lbl = ctl.EB
	elseif kind == "PN" then lbl = ctl.NP
	else lbl = ctl.NB end
	if not lbl then
		lastAction = kind .. " tidak ditemukan"
		return false
	end
	local ok = click(pickTarget(lbl))
	lastAction = kind .. (n or "") .. (ok and " diklik" or " GAGAL")
	return ok
end

local function apply(kind, n)
	if dry then return end
	if kind ~= "P" and curPower ~= 0 then
		if not press("PN") then return end
		curPower = 0
		task.wait(0.15)
	end
	if kind ~= "B" and kind ~= "EB" and curBrake ~= 0 then
		if not press("BN") then return end
		curBrake = 0
		task.wait(0.15)
	end
	if kind == "P" and curPower ~= n then
		if press("P", n) then curPower = n end
	elseif kind == "B" and curBrake ~= n then
		if press("B", n) then curBrake = n end
	elseif kind == "EB" and curBrake ~= 9 then
		if press("EB") then curBrake = 9 end
	end
end

-- ===== klakson di S.35 =====
local hornPos
local horned, whistleDist, whistleSeen = false, nil, false

local tapIconRef

local function honk()
	if not hornPos then
		lastAction = tapIconRef(2, CFG.HORN_HOLD) and "klakson dibunyikan" or "ikon klakson tidak ketemu"
		return
	end
	if not VIM or (not tapOff and not calibrate()) then return end
	local p = hornPos + tapOff
	pcall(rawTap, p.X, p.Y, CFG.HORN_HOLD, 8)
	lastAction = "klakson dibunyikan"
end

-- kartu "8K - Whistle": cari jaraknya, bunyikan sekali saat sudah dekat
local function cardDistance(title, pool)
	local c = center(title)
	local best, dist = nil, nil
	for _, q in ipairs(pool) do
		local d = parseDist(tx(q))
		if d then
			local off = center(q) - c
			-- harus di kartu yang sama: jarak sinyal di kanan layar tidak boleh ikut terbaca
			if math.abs(off.Y) < 25 and math.abs(off.X) < 200 then
				local score = math.abs(off.X) + 5 * math.abs(off.Y)
				if not best or score < best then best, dist = score, d end
			end
		end
	end
	return dist
end

local function checkHorn(pool)
	whistleDist, whistleSeen = nil, false
	for _, o in ipairs(pool) do
		if tx(o):lower():find("whistle", 1, true) then
			whistleSeen = true
			whistleDist = cardDistance(o, pool)
			if whistleDist then break end
		end
	end
	if not whistleDist or whistleDist > CFG.HORN_DIST + 10 then
		horned = false
	elseif whistleDist <= CFG.HORN_DIST and whistleDist > -5 and not horned
		and enabled and not dry then
		horned = true
		task.spawn(honk)
	end
end

-- minta pengguna menyentuh tombol klakson sekali
local function setupHorn()
	enabled, hornPos = false, nil
	lastAction = "sentuh tombol KLAKSON"
	local con = UIS.InputBegan:Connect(function(i)
		if i.UserInputType ~= Enum.UserInputType.Touch and i.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
		hornPos = hornPos or Vector2.new(i.Position.X, i.Position.Y)
	end)
	local t0 = os.clock()
	while not hornPos and os.clock() - t0 < 20 and alive do task.wait(0.1) end
	con:Disconnect()
	if not hornPos then
		lastAction = "set klakson batal"
		return
	end
	task.wait(1.5)
	honk() -- tes: klakson harus berbunyi lagi dengan sendirinya
	lastAction = "tes klakson selesai"
end

-- ===== pintu =====
local doors = { buka = {}, tutup = {} }
local recording, recCon, panel
local doorStep = 0

local saveRef

local function record(which)
	if recCon then
		recCon:Disconnect()
		recCon = nil
		lastAction = "rekam " .. recording .. ": " .. #doors[recording] .. " tap"
		recording = nil
		if saveRef then saveRef() end
		return
	end
	enabled, recording, doors[which] = false, which, {}
	lastAction = "merekam " .. which .. ", tekan lagi utk selesai"
	recCon = UIS.InputBegan:Connect(function(i)
		if i.UserInputType ~= Enum.UserInputType.Touch and i.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
		local x, y = i.Position.X, i.Position.Y
		local a, sz = panel.AbsolutePosition, panel.AbsoluteSize
		if panel.Visible and x >= a.X and x <= a.X + sz.X and y >= a.Y and y <= a.Y + sz.Y then return end
		table.insert(doors[which], Vector2.new(x, y))
	end)
end

local function playDoors(which)
	if dry or not VIM or (not tapOff and not calibrate()) then return end
	for _, pos in ipairs(doors[which]) do
		local q = pos + tapOff
		pcall(rawTap, q.X, q.Y, 0.1, 9)
		task.wait(0.8)
	end
	lastAction = "pintu " .. which
end

-- ===== ikon toolbar & simpan tap =====
local TAP_FILE = "KRLAuto_tap.json"
local toolbarCount = 0

local function saveTaps()
	pcall(function()
		local function pack(list)
			local out = {}
			for _, p in ipairs(list) do out[#out + 1] = { p.X, p.Y } end
			return out
		end
		writefile(TAP_FILE, HttpService:JSONEncode({
			horn = pack(hornPos and { hornPos } or {}), buka = pack(doors.buka), tutup = pack(doors.tutup),
		}))
	end)
end

pcall(function()
	if not (isfile and isfile(TAP_FILE)) then return end
	local d = HttpService:JSONDecode(readfile(TAP_FILE))
	for _, which in ipairs({ "buka", "tutup" }) do
		for _, p in ipairs(d[which] or {}) do table.insert(doors[which], Vector2.new(p[1], p[2])) end
	end
	if d.horn and d.horn[1] then hornPos = Vector2.new(d.horn[1][1], d.horn[1][2]) end
end)

saveRef = saveTaps

-- urutan ikon: (<), petir, klakson, pintu, lampu, wiper, kamera, kamera, telepon, film
local function toolbarRow()
	local root = pg:FindFirstChild("DrivingBaru")
	local sp = root and root:FindFirstChild("Kanan") and root.Kanan:FindFirstChild("Speedo")
	if not sp then return {} end
	local top = sp.AbsolutePosition.Y
	local row = {}
	for _, o in ipairs(root:GetDescendants()) do
		if o:IsA("GuiButton") and shown(o) then
			local sz, c = o.AbsoluteSize, center(o)
			if sz.X >= 12 and sz.X <= 80 and sz.Y <= 80 and c.Y < top and c.Y > top - 70 then
				row[#row + 1] = o
			end
		end
	end
	table.sort(row, function(a, b) return center(a).X < center(b).X end)
	local out = {}
	for _, o in ipairs(row) do
		if #out == 0 or center(o).X - center(out[#out]).X > 10 then out[#out + 1] = o end
	end
	return out
end

-- nomor: 1 = pantograf, 2 = klakson, 3 = pintu
local function toolbarIcon(i)
	local row = toolbarRow()
	toolbarCount = #row
	if #row == 10 then return row[i + 1] end
	if #row == 9 then return row[i] end
	return nil
end

local function tapIcon(i, hold)
	local btn = toolbarIcon(i)
	if not btn or dry or not VIM or (not tapOff and not calibrate()) then return false end
	local p = center(btn) + tapOff
	return (pcall(rawTap, p.X, p.Y, hold, 8))
end

tapIconRef = tapIcon

local stallSince, pantoTried = nil, false
local everMoved = false -- sudah pernah jalan = pantograf pasti naik

-- daya sudah diberi tapi kereta diam 8 detik: naikkan pantograf (sekali saja)
local function checkPanto(v, kind, now)
	if v > 3 then everMoved = true end
	-- ikon petir adalah saklar: jangan ditekan lagi setelah kereta pernah jalan
	if everMoved then stallSince = nil return end
	if not enabled or dry or v >= 0.5 or kind ~= "P" then
		stallSince = nil
		return
	end
	stallSince = stallSince or now
	if not pantoTried and now - stallSince >= 8 then
		pantoTried = true
		task.spawn(function()
			lastAction = tapIcon(1) and "pantograf ditekan" or "ikon pantograf tidak ketemu"
		end)
	end
end

-- ===== keputusan =====
local function speedo()
	local cur = pg
	for _, name in ipairs({ "DrivingBaru", "Kanan", "Speedo" }) do
		cur = cur and cur:FindFirstChild(name)
	end
	return cur
end

-- ambil angka limit dari sekumpulan label (abaikan bayangan "888" dan label transparan)
local function readLimit(list)
	table.sort(list, function(m, k) return m.x < k.x end)
	local str, last = "", nil
	for _, f in ipairs(list) do
		local d = f.o.TextTransparency < 0.5 and tx(f.o):gsub("[^%d]", "") or ""
		if d ~= "" and not d:match("^8+$") and d ~= last then
			local val = tonumber(d)
			if #d >= 2 and val >= 15 and val <= 160 then return val end
			str, last = str .. d, d
		end
	end
	local val = tonumber(str)
	if val and val >= 15 and val <= 160 then return val end
end

local function allowed(d, vEnd)
	local ms = vEnd / 3.6
	return math.sqrt(ms * ms + 2 * CFG.DECEL * math.max(d, 0)) * 3.6
end

local function chooseNotch(v, va)
	if va < 1.5 and v < 3 then return "B", CFG.HOLD_BRAKE end
	local diff = va - v
	if diff < -CFG.OVER_BAND then return "B", math.clamp(math.ceil(-diff / 4), 1, 8) end
	if diff > CFG.UNDER_BAND then return "P", math.clamp(math.ceil(diff / 10), 1, 5) end
	return "N", 0
end

-- true jika HUD jelas menulis pintu masih terbuka (tombol "Close doors" tidak terhitung)
local function doorsStillOpen(pool)
	for _, o in ipairs(pool) do
		local t = tx(o):lower()
		if t:find("pintu terbuka", 1, true) or t:find("doors open", 1, true) or t:find("door open", 1, true) then
			return true
		end
	end
	return false
end

local hud = { lever = "-" }
local hudUpdate, hudReset
local brakeLog, wasBraking, redCount = {}, false, 0
local departAt -- jadwal berangkat (detik sejak 00:00)

local function tick()
	local pool = {}
	for _, o in ipairs(pg:GetDescendants()) do
		if (o:IsA("TextLabel") or o:IsA("TextButton") or o:IsA("TextBox")) and o.Text ~= "" and shown(o)
			and not o:IsDescendantOf(gui) then
			pool[#pool + 1] = o
		end
	end

	-- label terdekat yang lolos pred; filter(dx, dy) membatasi arah
	local function nearest(anchor, pred, wy, filter)
		local a = center(anchor)
		local best, bs, bv
		for _, o in ipairs(pool) do
			if o ~= anchor then
				local val = pred(tx(o))
				if val ~= nil then
					local d = center(o) - a
					if not filter or filter(d.X, d.Y) then
						local s = math.abs(d.X) + wy * math.abs(d.Y)
						if not bs or s < bs then best, bs, bv = o, s, val end
					end
				end
			end
		end
		return best, bv
	end

	local speedAnchor
	local v, limit, marker, station, sigDist, sigCol, sigName
	local restr = {}
	local new = { P = {}, B = {} }
	local ns = {}

	for _, o in ipairs(pool) do
		local t = tx(o)
		local lt = t:lower()
		local p, b = t:match("^P([1-5])$"), t:match("^B([1-8])$")
		if lt == "km/h" then
			-- angka kecepatan tepat di atas tulisan km/h
			local _, val = nearest(o, num, 1, function(dx, dy) return math.abs(dx) < 25 and dy < 0 and dy > -45 end)
			v = val or v
			if val then speedAnchor = o end
		elseif lt == "limit" then
			-- angka limit tepat di bawah tulisan LIMIT
			local found, a = {}, center(o)
			for _, q in ipairs(pool) do
				local d = center(q) - a
				if q ~= o and math.abs(d.X) < 45 and d.Y > 0 and d.Y < 40 then
					found[#found + 1] = { x = d.X, o = q }
				end
			end
			limit = readLimit(found) or limit
		elseif lt:find("speed limit", 1, true) and not lt:find("end of", 1, true) then
			local d = cardDistance(o, pool)
			local vr
			local card = o.Parent
			for _ = 1, 3 do
				if vr or not card or card == pg or not card:IsA("GuiObject") then break end
				for _, q in ipairs(card:GetDescendants()) do
					if q:IsA("TextLabel") and s
