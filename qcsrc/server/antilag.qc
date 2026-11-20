#include "antilag.qh"

#include <common/monsters/sv_monsters.qh>
#include <common/state.qh>
#include <common/stats.qh>
#include <common/teams.qh>
#include <common/vehicles/all.qh>
#include <common/weapons/_all.qh>
.float warpzone_teleport_time; // declared in lib/warpzone/server.qc; read by antilag_tap_begin
#include <server/antilag.qh>
#include <server/intermission.qh>
#include <server/weapons/common.qh>

const int ANTILAG_MAX_ORIGINS = 64;
.vector antilag_origins[ANTILAG_MAX_ORIGINS];
.float antilag_times[ANTILAG_MAX_ORIGINS];
.int antilag_index;
.vector antilag_saved_origin;
.float antilag_takenback;

// Hitbox size history for g_antilag_bbox: a ring of the last few size CHANGES.
// If more than ANTILAG_SIZE_LOG changes happen inside the rewind window, lookups use the oldest.
const int ANTILAG_SIZE_LOG = 8;
.float antilag_size_times[ANTILAG_SIZE_LOG];
.vector antilag_size_mins[ANTILAG_SIZE_LOG];
.vector antilag_size_maxs[ANTILAG_SIZE_LOG];
.vector antilag_size_vofs[ANTILAG_SIZE_LOG];
.int antilag_size_head; // newest entry
.int antilag_size_count; // 0 = no baseline yet
.int antilag_size_rewound; // entry we applied + 1, 0 = none
.vector antilag_saved_mins, antilag_saved_maxs, antilag_saved_vofs;

.float antilag_debug;

// log a size change at time t (no-op if unchanged, the same t overwrites in place)
void antilag_record_size(entity e, entity store, float t)
{
	// spectators are never taken back and antilag_clear on spawn discards their history
	if (!autocvar_g_antilag_bbox || (IS_CLIENT(e) && !IS_PLAYER(e)))
	{
		store.antilag_size_count = 0;
		return;
	}

	int j = store.antilag_size_head;
	if (!store.antilag_size_count)
	{
		// no baseline yet (after antilag_clear, or monsters/nades which never get one); date it
		// before all samples so a second change at this same t adds an entry, not overwrites it
		t = -2342;
		store.antilag_size_count = 1;
	}
	else if (e.mins == store.antilag_size_mins[j] && e.maxs == store.antilag_size_maxs[j]
	&& e.view_ofs == store.antilag_size_vofs[j])
		return;
	else if (store.antilag_size_times[j] != t)
	{
		if (++j >= ANTILAG_SIZE_LOG)
			j = 0;
		store.antilag_size_head = j;
		if (store.antilag_size_count < ANTILAG_SIZE_LOG)
			++store.antilag_size_count;
	}
	store.antilag_size_times[j] = t;
	store.antilag_size_mins[j] = e.mins;
	store.antilag_size_maxs[j] = e.maxs;
	store.antilag_size_vofs[j] = e.view_ofs;
}

void antilag_record(entity e, entity store, float t)
{
	if (e.vehicle) {
		if (e.vehicle.vehicle_flags == VHF_PLAYERSLOT) return;
		antilag_record(e.vehicle, e.vehicle, t);
	}

	if (time < store.antilag_times[store.antilag_index]) return;
	++store.antilag_index;
	if (store.antilag_index >= ANTILAG_MAX_ORIGINS)
		store.antilag_index = 0;
	store.antilag_times[store.antilag_index] = t;
	store.antilag_origins[store.antilag_index] = e.origin;
	antilag_record_size(e, store, t);

	if (store.antilag_debug)
		te_spark(antilag_takebackorigin(e, store, t - store.antilag_debug), '0 0 0', 32);
}

// finds the index BEFORE t
float antilag_find(entity e, entity store, float t)
{
	for(int i = store.antilag_index; i > 0; --i)
		if(store.antilag_times[i] >= t)
			if(store.antilag_times[i - 1] < t)
				return i - 1;

	if(store.antilag_times[0] >= t)
		if(store.antilag_times[ANTILAG_MAX_ORIGINS - 1] < t)
			return ANTILAG_MAX_ORIGINS - 1;

	for(int i = ANTILAG_MAX_ORIGINS - 1; i > store.antilag_index + 1; --i)
		if(store.antilag_times[i] >= t)
			if(store.antilag_times[i - 1] < t)
				return i - 1;

	// if we get here, t is sandwiched nowhere, so let's assume it's in the present
	return -1;
}

// only undoes our own change: if something resized the entity during the window
// (e.g. vehicles_exit in Damage), that is kept
void antilag_restore_size(entity e, entity store)
{
	if (!store.antilag_size_rewound)
		return;
	int j = store.antilag_size_rewound - 1;
	store.antilag_size_rewound = 0;
	if (e.mins == store.antilag_size_mins[j] && e.maxs == store.antilag_size_maxs[j])
	{
		e.mins = store.antilag_saved_mins;
		e.maxs = store.antilag_saved_maxs;
		e.size = e.maxs - e.mins;
	}
	if (e.view_ofs == store.antilag_size_vofs[j])
		e.view_ofs = store.antilag_saved_vofs;
}

// i0 is antilag_find(e, store, t)
void antilag_takeback_size(entity e, entity store, float t, int i0)
{
	if (!store.antilag_size_count || i0 < 0)
		return; // no history or in the present: keep the current size

	// use the sample the client displays at t: CSQC snaps discrete state (duck, corpse)
	// to the newest snapshot while the origin still interpolates toward it
	int i = i0 + 1;
	if (i >= ANTILAG_MAX_ORIGINS)
		i = 0;
	// antilag_find puts t == times[i] into (times[i0], times[i]], but at exactly that
	// time the client already interpolates from sample i toward i + 1 and shows the
	// discrete state of i + 1 (cl.time often lands exactly on snapshot times);
	// 0.1ms tolerance for float rounding of t
	if (t >= store.antilag_times[i] - 0.0001)
	{
		if (i == store.antilag_index)
			return; // newest sample: the next one is the present
		if (++i >= ANTILAG_MAX_ORIGINS)
			i = 0;
	}

	// newest logged size at or before that sample, else the oldest we still have
	float T = store.antilag_times[i];
	int j = store.antilag_size_head;
	for (int n = store.antilag_size_count - 1; n > 0 && store.antilag_size_times[j] > T; --n)
		if (--j < 0)
			j = ANTILAG_SIZE_LOG - 1;

	if (store.antilag_size_mins[j] == e.mins && store.antilag_size_maxs[j] == e.maxs
	&& store.antilag_size_vofs[j] == e.view_ofs)
		return;

	store.antilag_saved_mins = e.mins;
	store.antilag_saved_maxs = e.maxs;
	store.antilag_saved_vofs = e.view_ofs;
	// no setsize: it would only relink, and the caller's setorigin does that anyway
	e.mins = store.antilag_size_mins[j];
	e.maxs = store.antilag_size_maxs[j];
	e.size = e.maxs - e.mins;
	e.view_ofs = store.antilag_size_vofs[j]; // Headshot() box uses view_ofs_z with maxs_z
	store.antilag_size_rewound = j + 1;
}

vector antilag_takebackorigin_at(entity e, entity store, float t, int i0)
{
	if (i0 < 0)
	{
		// IN THE PRESENT
		if(store.antilag_takenback)
			return store.antilag_saved_origin;
		else
			return e.origin;
	}
	int i1 = i0 + 1;
	if (i1 >= ANTILAG_MAX_ORIGINS)
		i1 = 0;

	return lerpv(store.antilag_times[i0], store.antilag_origins[i0], store.antilag_times[i1], store.antilag_origins[i1], t);
}

vector antilag_takebackorigin(entity e, entity store, float t)
{
	return antilag_takebackorigin_at(e, store, t, antilag_find(e, store, t));
}

vector antilag_takebackavgvelocity(entity e, entity store, float t0, float t1)
{
	if (t0 >= t1) return '0 0 0';
	vector o0 = antilag_takebackorigin(e, store, t0);
	vector o1 = antilag_takebackorigin(e, store, t1);
	return (o1 - o0) * (1 / (t1 - t0));
}

void antilag_takeback(entity e, entity store, float t)
{
	if (e.vehicle) {
		if (e.vehicle.vehicle_flags == VHF_PLAYERSLOT) return;
		antilag_takeback(e.vehicle, e.vehicle, t);
	}

	if (!store.antilag_takenback)
		store.antilag_saved_origin = e.origin;

	int i0 = antilag_find(e, store, t);
	antilag_restore_size(e, store); // nested takeback: start from the present size again
	if (autocvar_g_antilag_bbox)
		antilag_takeback_size(e, store, t, i0); // before setorigin so its relink uses both

	vector org = antilag_takebackorigin_at(e, store, t, i0);
	setorigin(e, org);
	store.antilag_takenback = true;
}

void antilag_restore(entity e, entity store)
{
	if (e.vehicle) {
		if (e.vehicle.vehicle_flags == VHF_PLAYERSLOT) return;
		antilag_restore(e.vehicle, e.vehicle);
	}

	if (!store.antilag_takenback) return;

	antilag_restore_size(e, store);
	setorigin(e, store.antilag_saved_origin);
	store.antilag_takenback = false;
}

void antilag_clear(entity e, entity store)
{
	// the caller just set the size authoritatively (e.g. setsize in PutPlayerInServer),
	// never restore an old saved size over it
	store.antilag_size_rewound = 0;
	antilag_restore(e, store);
	for (int i = 0; i < ANTILAG_MAX_ORIGINS; ++i) {
		store.antilag_times[i] = -2342;
		store.antilag_origins[i] = e.origin;
	}
	store.antilag_index = ANTILAG_MAX_ORIGINS - 1; // next one is 0
	store.antilag_size_count = 0; // the next record adopts the current size
}

// TODO: use a single intrusive list across all antilagged entities
void antilag_takeback_all(entity ignore, float lag)
{
	FOREACH_CLIENT(IS_PLAYER(it) && it != ignore, antilag_takeback(it, CS(it), time - lag));
	IL_EACH(g_monsters, it != ignore,
	{
		antilag_takeback(it, it, time - lag);
	});
	IL_EACH(g_projectiles, it != ignore && it.classname == "nade",
	{
		antilag_takeback(it, it, time - lag);
	});
}

void antilag_restore_all(entity ignore)
{
	FOREACH_CLIENT(IS_PLAYER(it) && it != ignore, antilag_restore(it, CS(it)));
	IL_EACH(g_monsters, it != ignore,
	{
		antilag_restore(it, it);
	});
	IL_EACH(g_projectiles, it != ignore && it.classname == "nade",
	{
		antilag_restore(it, it);
	});
}

// ---- g_antilag_bbox_compare (experiment, remove afterwards), see antilag.qh

int antilag_cmp_diffs, antilag_cmp_diffs_alive_enemy;

// while e is taken back: give it its present hitbox size again (present) or the rewound one
int antilag_bbox_present(entity e, entity store, bool present)
{
	if (!store.antilag_takenback || !store.antilag_size_rewound)
	{
		if (present)
			e.antilag_cmp_then_z = e.antilag_cmp_now_z = e.maxs.z;
		return 0;
	}
	int j = store.antilag_size_rewound - 1;
	vector m = store.antilag_size_maxs[j];
	if (present)
	{
		e.antilag_cmp_then_z = m.z;
		e.antilag_cmp_now_z = store.antilag_saved_maxs.z;
		e.mins = store.antilag_saved_mins;
		e.maxs = store.antilag_saved_maxs;
		e.view_ofs = store.antilag_saved_vofs;
	}
	else
	{
		// exactly what antilag_takeback_size applied, so antilag_restore_size still recognizes it
		e.mins = store.antilag_size_mins[j];
		e.maxs = m;
		e.view_ofs = store.antilag_size_vofs[j];
	}
	e.size = e.maxs - e.mins;
	setorigin(e, e.origin); // relink with the new size
	return 1;
}

// After antilag_takeback_all(ignore, ...): switch every rewound hitbox size to the present one
// (present = true, which is the antilag before g_antilag_bbox) or back to the rewound one.
// Returns how many entities have a rewound size: if 0, the two can't differ.
int antilag_bbox_present_all(entity ignore, bool present)
{
	int n = 0;
	FOREACH_CLIENT(IS_PLAYER(it) && it != ignore,
	{
		n += antilag_bbox_present(it, CS(it), present);
	});
	IL_EACH(g_monsters, it != ignore,
	{
		n += antilag_bbox_present(it, it, present);
	});
	IL_EACH(g_projectiles, it != ignore && it.classname == "nade",
	{
		n += antilag_bbox_present(it, it, present);
	});
	return n;
}

string antilag_bbox_hull(entity e, float z)
{
	if (z == STAT(PL_MAX, e).z)
		return "stand";
	if (z == STAT(PL_CROUCH_MAX, e).z)
		return "crouch";
	return ftos(z);
}

string antilag_bbox_name(entity e)
{
	return strcat("#", itos(e.playerid), " \"", strreplace("\"", "'", strdecolorize(e.netname)), "\"");
}

// Compares the marks the shot left (.antilag_cmp_*), logs the players where the real shot and the
// one with the present hitbox sizes disagree, and clears the marks.
// "bbox_only": only the real shot hit (a hit the old antilag would have missed)
// "old_only": only the old antilag would have hit
void antilag_bbox_compare_finish(entity shooter, float lag, string wepname)
{
	FOREACH_CLIENT(IS_PLAYER(it),
	{
		string res = "";
		if (it.antilag_cmp_real != it.antilag_cmp_hit)
			res = (it.antilag_cmp_real ? "hit=bbox_only" : "hit=old_only");
		else if (it.antilag_cmp_real && it.antilag_cmp_real_hs != it.antilag_cmp_hs)
			res = (it.antilag_cmp_real_hs ? "headshot=bbox_only" : "headshot=old_only");
		if (res != "")
		{
			bool enemy = !SAME_TEAM(shooter, it);
			++antilag_cmp_diffs;
			if (enemy && !it.antilag_cmp_dead)
				++antilag_cmp_diffs_alive_enemy;
			// builtins get at most 8 parameters, hence the pieces
			string state = strcat((it.antilag_cmp_dead ? "dead" : "alive"), (enemy ? ",enemy" : ",teammate"));
			string who = strcat(" hull=", antilag_bbox_hull(it, it.antilag_cmp_then_z), ">",
				antilag_bbox_hull(it, it.antilag_cmp_now_z), " shooter=", antilag_bbox_name(shooter),
				" target=", antilag_bbox_name(it));
			LOG_INFOF("ANTILAG_BBOX_DIFF %s map=%s weapon=%s lag=%dms %s target=%s%s",
				strftime(true, "%Y-%m-%d %H:%M:%S"), GetMapname(), wepname, rint(lag * 1000), res, state, who);
		}
		it.antilag_cmp_hit = it.antilag_cmp_hs = it.antilag_cmp_real = it.antilag_cmp_real_hs = false;
		it.antilag_cmp_dead = false;
	});
}

// once per map (from Shutdown)
void antilag_bbox_compare_stats()
{
	if (!antilag_cmp_shots)
		return;
	LOG_INFOF("ANTILAG_BBOX_STATS %s map=%s minutes=%.1f shots=%d rewound=%d diffs=%d diffs_alive_enemy=%d",
		strftime(true, "%Y-%m-%d %H:%M:%S"), GetMapname(), time / 60,
		antilag_cmp_shots, antilag_cmp_rewound, antilag_cmp_diffs, antilag_cmp_diffs_alive_enemy);
}

// ---- end of g_antilag_bbox_compare

// Is the move PM_UpdateButtons is copying a genuinely new client move, or the engine
// re-applying the old host_client->cmd? Called before the copy, so store still holds the
// previous apply.
//  - async (clmovement, outside StartFrame..EndFrame, from SV_ExecuteClientMoves): always a
//    new move, except the second half of a > 50ms move split (same time, same cmd)
//  - in-frame (sync path, SV_Physics_ClientEntity_PreThink): SV_ApplyClientMove re-applies
//    the same cmd every frame. The engine only writes a new ping when it reads a move
//    (sv_user.c SV_ExecuteClientMoves), so any change in ping/aim/movement/attack means a
//    new move. If nothing changed:
//    - the newest new move came in async: this is the clmovement input timeout
//      (sv_phys.c SV_Physics_ClientEntity_PreThink) re-applying it
//    - pure sync mode (vehicles, cl_movement 0, sv_clmovement_minping): a new packet
//      identical in all of these (still player, steady lag) can't be told apart from a
//      re-apply, so it's only treated as one for up to sv_clmovement_inputtimeout, which
//      bounds the age that can be wrongly added
bool antilag_input_isnew(entity this, entity store)
{
	bool same = (this.ping == store.ping
		&& this.v_angle == store.v_angle
		&& this.movement == store.movement
		&& boolean(this.button0) == store.antilag_input_atk_raw);
	if (!antilag_inframe)
		return !(same && store.antilag_input_recv == time);
	if (!same)
		return true;
	if (store.antilag_input_async)
		return false;
	return (time - store.antilag_input_recv >= autocvar_sv_clmovement_inputtimeout);
}

// bookkeeping for g_antilag_inputtime, written regardless of the cvar and read only when it is set
void antilag_input_update(entity this, entity store, bool isnew, bool prev_atk)
{
	store.antilag_input_atk_raw = boolean(this.button0);
	if (!isnew)
		return; // recv/ping keep describing the move whose aim is still in the edict fields
	store.antilag_input_recv = time; // QC time == sv.time == this move's receivetime for a new move
	store.antilag_input_ping = this.ping;
	store.antilag_input_async = !antilag_inframe;
	// secondary fire / hook used in this frame's moves: the offhand and secondary code also
	// runs inside W_WeaponFrame and reads v_angle, so the press aim must not be swapped in
	// for them (see antilag_tap_begin)
	if (store.button3 || store.button6)
		store.antilag_tap_other = true;
	// bug #2b: weapons only see the last move of a frame. Latch the first fire press and its
	// aim so the per-frame W_WeaponFrame can use it even if a later move in the same frame
	// released it. prev_atk is the raw button of the previous apply: QC code that clears
	// CS(this).button0 after the copy (vehicle physplugs) must not make every held-fire move
	// look like a new press. Never latch in vehicles.
	if (store.button0 && !prev_atk && !store.antilag_tap_pending && !this.vehicle)
	{
		store.antilag_tap_pending = true;
		store.antilag_tap_va = this.v_angle;
		store.antilag_tap_recv = time;
		store.antilag_tap_ping = this.ping;
	}
}


// around the per-frame W_WeaponFrame loop (PlayerThink, frametime != 0), only with
// g_antilag_taplatch and a pending latch whose press the last move already released
void antilag_tap_begin(entity this)
{
	entity s = CS(this);
	s.antilag_tap_active = true;
	s.antilag_tap_saved_atk = s.button0;
	s.button0 = 1; // the press is never lost, even when its aim and time can't be used
	s.antilag_tap_saved_va = this.v_angle;
	s.antilag_tap_saved_recv = s.antilag_input_recv;
	s.antilag_tap_saved_ping = s.antilag_input_ping;
	// Use the press move's aim AND time (always together, so aim and rewind never mismatch)
	// only if:
	//  - nothing adjusted v_angle since the last apply (WarpZone_PlayerPhysics_FixVAngle,
	//    fixangle locks)
	//  - the press move isn't inside the warpzone v_angle fixup window (its raw aim lacks
	//    that transform)
	//  - no secondary fire / hook was used in this frame's moves (offhand code in
	//    W_WeaponFrame reads v_angle)
	// Otherwise fire with the last move's aim and time, which are consistent with each other.
	s.antilag_tap_va_swapped = (this.v_angle == s.v_angle
		&& !s.antilag_tap_other
		&& s.antilag_tap_recv - s.antilag_tap_ping * 0.001 >= this.warpzone_teleport_time);
	if (s.antilag_tap_va_swapped)
	{
		this.v_angle = s.antilag_tap_va;
		// antilag_latency() now rewinds to the press move's cmd.time
		s.antilag_input_recv = s.antilag_tap_recv;
		s.antilag_input_ping = s.antilag_tap_ping;
	}
	s.antilag_tap_va_set = this.v_angle;
}

void antilag_tap_end(entity this)
{
	entity s = CS(this);
	if (!s.antilag_tap_active)
		return;
	// keep anything the weapon frame itself changed
	if (s.button0 == 1)
		s.button0 = s.antilag_tap_saved_atk;
	if (s.antilag_tap_va_swapped && this.v_angle == s.antilag_tap_va_set)
		this.v_angle = s.antilag_tap_saved_va;
	s.antilag_input_recv = s.antilag_tap_saved_recv;
	s.antilag_input_ping = s.antilag_tap_saved_ping;
	s.antilag_tap_active = false;
	s.antilag_tap_pending = false;
}

float antilag_latency(entity e)
{
	if (autocvar_g_antilag_inputtime && IS_REAL_CLIENT(e))
	{
		entity s = CS(e);
		// antilag_input_recv/ping belong to the newest genuinely new move (see
		// antilag_input_isnew), i.e. the move whose aim is in v_angle. The age term grows on
		// frames where the engine got no new move, including the sync path (vehicles,
		// cl_movement 0) and input-timeout re-applies of the old cmd.
		if (s.antilag_input_recv)
			return min(0.4, max(0, time - s.antilag_input_recv) + s.antilag_input_ping * 0.001);
	}
	return ANTILAG_LATENCY_PING(e);
}

float antilag_getlag(entity e)
{
	float lag = ((IS_REAL_CLIENT(e)) ? ANTILAG_LATENCY(e) : 0);
	bool noantilag = ((IS_CLIENT(e)) ? CS_CVAR(e).cvar_cl_noantilag : false);
	if(autocvar_g_antilag == 0 || noantilag || lag < 0.001)
		lag = 0;

	return lag;
}

/*
==================
traceline_antilag

A version of traceline that must be used by SOLID_SLIDEBOX things that want to hit SOLID_CORPSE things with a trace attack
Additionally it moves players back into the past before the trace and restores them afterward.
==================
*/
void tracebox_antilag_force_wz(entity source, vector v1, vector mi, vector ma, vector v2,
	float nomonsters, entity forent, float lag,
	bool wz, WarpZone_trace_callback_t cb)
{
	if (lag < 0.001 // check whether antilagged traces are enabled
	|| !IS_REAL_CLIENT(forent)) // only antilag for clients
		lag = 0;

	// change shooter to SOLID_BBOX so the shot can hit corpses
	int oldsolid = source.dphitcontentsmask;
	if (source)
		source.dphitcontentsmask = DPCONTENTS_SOLID | DPCONTENTS_BODY | DPCONTENTS_CORPSE;

	if (lag)
		antilag_takeback_all(forent, lag);

	// do the trace
	if (wz)
		WarpZone_TraceBox_ThroughZone(v1, mi, ma, v2, nomonsters, forent, NULL, cb);
	else
	{
		tracebox(v1, mi, ma, v2, nomonsters, forent);
		if (cb)
			cb(v1, trace_endpos, v2);
	}

	// restore players to current positions
	if (lag)
		antilag_restore_all(forent);

	// restore shooter solid type
	if (source)
		source.dphitcontentsmask = oldsolid;
}

void traceline_antilag(entity source, vector v1, vector v2, float nomonsters, entity forent, float lag)
{
	if (autocvar_g_antilag != 2 || (IS_CLIENT(source) && CS_CVAR(source).cvar_cl_noantilag))
		lag = 0;
	traceline_antilag_force(source, v1, v2, nomonsters, forent, lag);
}
void WarpZone_traceline_antilag(entity source, vector v1, vector v2, float nomonsters, entity forent, float lag)
{
	if (autocvar_g_antilag != 2 || (IS_CLIENT(source) && CS_CVAR(source).cvar_cl_noantilag))
		lag = 0;
	WarpZone_traceline_antilag_force(source, v1, v2, nomonsters, forent, lag);
}

void tracebox_antilag(entity source, vector v1, vector mi, vector ma, vector v2, float nomonsters, entity forent, float lag)
{
	if (autocvar_g_antilag != 2 || (IS_CLIENT(source) && CS_CVAR(source).cvar_cl_noantilag))
		lag = 0;
	tracebox_antilag_force_wz(source, v1, mi, ma, v2, nomonsters, forent, lag, false, func_null);
}
void WarpZone_tracebox_antilag(entity source, vector v1, vector mi, vector ma, vector v2, float nomonsters, entity forent, float lag)
{
	if (autocvar_g_antilag != 2 || (IS_CLIENT(source) && CS_CVAR(source).cvar_cl_noantilag))
		lag = 0;
	tracebox_antilag_force_wz(source, v1, mi, ma, v2, nomonsters, forent, lag, true, func_null);
}
