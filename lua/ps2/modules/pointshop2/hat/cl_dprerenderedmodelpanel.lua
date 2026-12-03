--[[
	Inventory icon for PAC based items. Renders the outfit into a render target
	a few times and then only paints the cached texture.

	PAC3 automatically adds every entity that owns parts to pac.drawn_entities
	and draws those parts in the world every frame. The panel's entity is a
	ClientsideModel sitting at the world origin, so leaving the outfit attached
	makes every inventory icon render its hat at 0,0,0 for as long as the panel
	exists (the menu is only hidden on close, never removed). Parts are therefore
	only attached while the icon is being rendered and are removed afterwards.

	Hidden panels stop receiving Paint, so if the menu is closed while an icon is
	still rendering (e.g. F3 pressed twice during the first-open hitch) Paint can
	never detach the parts. A global Think watchdog detaches parts from any panel
	that has not painted recently; the icon stays dirty and resumes on next show.
]]--
local PANEL = {}

local draw_localplayer = nil
if draw_localplayer == nil then
	hook.Add("ShouldDrawLocalPlayer", "pac_draw_2d_entity", function()
		if draw_localplayer == true then
			return true
		end
	end)
end

-- Render targets can never be freed in GMod, so reuse them between panels.
Pointshop2.PreRenderRTPool = Pointshop2.PreRenderRTPool or { free = {}, created = 0 }
local rtPool = Pointshop2.PreRenderRTPool

local function clearRT( rt )
	render.PushRenderTarget( rt, 0, 0, 256, 256 )
		render.Clear( 47, 47, 47, 255, true, true )
	render.PopRenderTarget( )
end

local function acquireRT( )
	local entry = table.remove( rtPool.free )
	if entry then
		-- Reused targets still hold the previous panel's icon
		clearRT( entry.rt )
		return entry
	end

	rtPool.created = rtPool.created + 1
	local uid = "PS2RT_PreRender_" .. rtPool.created
	local rt = GetRenderTarget( uid, 256, 256 )
	clearRT( rt )
	local mat = CreateMaterial( uid .. "mat", "UnlitGeneric", {
		["$basetexture"] = rt:GetName( ),
	} )
	mat:SetTexture( "$basetexture", rt )
	return { rt = rt, mat = mat }
end

local function releaseRT( entry )
	if entry then
		table.insert( rtPool.free, entry )
	end
end

-- Panels that currently have PAC parts attached (weak keys: never keeps a panel alive)
local STALE_PAINT_TIME = 0.2
Pointshop2.PreRenderAttachedPanels = Pointshop2.PreRenderAttachedPanels or setmetatable( {}, { __mode = "k" } )
local attachedPanels = Pointshop2.PreRenderAttachedPanels

-- Rendering an icon attaches its PAC outfit and draws it for ~10 frames. Opening or
-- scrolling the inventory can reveal dozens of icons at once, so only a few may be
-- in progress at a time; the others keep showing their placeholder until a slot frees.
local MAX_ICONS_IN_PROGRESS = 4

local function iconsInProgress( )
	local n = 0
	for panel in pairs( attachedPanels ) do
		if IsValid( panel ) and panel.pacAttached and not panel.forceRender then
			n = n + 1
		end
	end
	return n
end

hook.Add( "Think", "PS2_PreRenderedModelPanel_DetachHidden", function( )
	if not next( attachedPanels ) then
		return
	end

	local now = RealTime( )
	for panel in pairs( attachedPanels ) do
		if not IsValid( panel ) then
			-- OnRemove already detached the parts
			attachedPanels[panel] = nil
		elseif not panel.pacAttached then
			attachedPanels[panel] = nil
		elseif now - ( panel.LastPaint or 0 ) > STALE_PAINT_TIME then
			-- Panel was hidden mid-render: drop the parts, finish rendering when shown again
			panel:DetachPac( )
			if panel.dirty then
				panel:MarkDirty( )
			end
		end
	end
end )

function PANEL:Init( )
	self.dirty = true
end

-- Remove all PAC parts from the entity and take it out of PAC's world render list
function PANEL:DetachPac( )
	local ent = self.Entity
	if IsValid( ent ) and ent.pac_outfits then
		for uid, part in pairs( ent.pac_outfits ) do
			if part.IsValid and part:IsValid( ) then
				part:Remove( )
			end
		end
		ent.pac_outfits = {}
		ent.pac_part_find_cache = {}
	end
	if IsValid( ent ) then
		pac.UnhookEntityRender( ent )
	end
	self.pacAttached = false
	attachedPanels[self] = nil
end

function PANEL:AttachPac( )
	if self.pacAttached or not IsValid( self.Entity ) or not self.pacOutfit then
		return
	end
	if not self.Entity.AttachPACPart then
		self.Entity.Owner = self.Entity
		pac.SetupENT( self.Entity, "Owner" )
	end
	self.Entity:AttachPACPart( self.pacOutfit )
	-- AttachPACPart hooks the entity into PAC's world rendering, undo that.
	-- We hook it manually only while painting the icon.
	pac.UnhookEntityRender( self.Entity )
	self.pacAttached = true
	self.LastPaint = RealTime( )
	attachedPanels[self] = true
end

function PANEL:SetPacOutfit( outfit )
	if not outfit then
		error( "DPreRenderedModelPanel:SetPacOutfit called without outfit" )
	end

	self:DetachPac( )
	self.pacOutfit = outfit
	self:MarkDirty( )
end

function PANEL:SetViewInfo( viewInfo )
	self.viewInfo = viewInfo
	self:MarkDirty( )
end

function PANEL:SetModel( mdl )
	self:DetachPac( )
	DModelPanel.SetModel( self, mdl )
	self.Entity.Owner = self.Entity
	pac.SetupENT( self.Entity, "Owner" )
	self:MarkDirty( )
end

function PANEL:ApplyModelInfo( modelInfo )
	self:SetModel( modelInfo.model )

	local groups = string.Explode( " ", modelInfo.bodygroups )
	for k = 0, self.Entity:GetNumBodyGroups( ) - 1 do
		if ( self.Entity:GetBodygroupCount( k ) <= 1 ) then continue end
		self.Entity:SetBodygroup( k, groups[ k + 1 ] or 0 )
	end

	if self.Entity:SkinCount( ) - 1 > 0 then
		self.Entity:SetSkin( modelInfo.skin )
	end
end

function PANEL:Paint( w, h )
	self.LastPaint = RealTime( )

	if not self.rtEntry then
		self.rtEntry = acquireRT( )
		self.rt, self.mat = self.rtEntry.rt, self.rtEntry.mat
	end

	if not self.dirty and not self.forceRender then
		-- e.g. icon was deselected: drop parts that were kept for live rendering
		if self.pacAttached then
			self:DetachPac( )
		end
		self:PaintCached( w, h )
		return
	end

	-- Wait for a free render slot before starting; icons already in progress continue
	if self.pacOutfit and not self.pacAttached and not self.forceRender
	   and iconsInProgress( ) >= MAX_ICONS_IN_PROGRESS then
		self:PaintCached( w, h )
		return
	end

	render.PushRenderTarget(self.rt, 0, 0, 256, 256)
		render.Clear( 47, 47, 47, 255, true, true )
		self:PaintActual( 256, 256 )
	render.PopRenderTarget()

	self.mat:SetTexture( "$basetexture", self.rt )

	self:PaintCached( w, h )

	self.framesDrawn = self.framesDrawn or 0
	self.framesDrawn = self.framesDrawn + 1
	if self.framesDrawn > 10 then
		self.dirty = false
		-- Icon is cached in the render target, free the PAC parts
		-- (and the clientside models they create) until needed again.
		if not self.forceRender then
			self:DetachPac( )
		end
	end
end

function PANEL:MarkDirty( )
	self.framesDrawn = 0
	self.dirty = true
end

function PANEL:PaintCached( w, h )
	render.PushFilterMin( TEXFILTER.ANISOTROPIC );
	render.PushFilterMag( TEXFILTER.ANISOTROPIC );
		surface.SetDrawColor( color_white )
		surface.SetMaterial( self.mat )
		surface.DrawTexturedRectUV( 0, 0, w, h, 0, 0, w / 128, h / 128 )
	render.PopFilterMag( )
	render.PopFilterMin( )
end

function PANEL:PaintActual( w, h )
	if not IsValid( self.Entity ) or
	   not self.pacOutfit or
	   not self.viewInfo then
		return
	end

	self:AttachPac( )

	local ent = self.Entity
	for k, v in pairs( ent.pac_outfits or {} ) do
		pac.HookEntityRender( ent, v )
	end
	pac.ShowEntityParts( ent )

	pac.FrameNumber = pac.FrameNumber + 100
	if pac.Think then pac.Think() end
	-- PAC's own Think only updates entities in pac.drawn_entities, which we
	-- removed ourselves from, so run the part update manually.
	pac.RenderOverride( ent, "update" )

	cam.Start3D( self.viewInfo.origin, self.viewInfo.angles, self.viewInfo.fov - 20, 0, 0, w, h, 5, 4096 )
		cam.IgnoreZ( true )
		render.SuppressEngineLighting( true )
		render.SetLightingOrigin( ent:GetPos() )
		render.ResetModelLighting( self.colAmbientLight.r/255, self.colAmbientLight.g/255, self.colAmbientLight.b/255 )
		render.SetColorModulation( self.colColor.r/255, self.colColor.g/255, self.colColor.b/255 )
		render.SetBlend( self.colColor.a/255 )

		for i=0, 6 do
			local col = self.DirectionalLight[ i ]
			if ( col ) then
				render.SetModelLighting( i, col.r/255, col.g/255, col.b/255 )
			end
		end

		draw_localplayer = true
		pac.FlashlightDisable( true )
			pac.RenderOverride( ent, "opaque" )
			pac.RenderOverride( ent, "translucent", true )
			ent:DrawModel( )
			pac.RenderOverride( ent, "translucent", true )
		pac.FlashlightDisable( false )
		draw_localplayer = false

		cam.IgnoreZ( false )
		render.SuppressEngineLighting( false )
	cam.End3D( )

	-- Take the entity back out of PAC's world render list
	pac.HideEntityParts( ent )
	pac.UnhookEntityRender( ent )
end

function PANEL:OnRemove( )
	self:DetachPac( )
	releaseRT( self.rtEntry )
	self.rtEntry = nil
	if DModelPanel.OnRemove then
		DModelPanel.OnRemove( self )
	end
end

vgui.Register( "DPreRenderedModelPanel", PANEL, "DModelPanel" )
