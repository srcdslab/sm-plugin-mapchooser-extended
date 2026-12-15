/**
 * vim: set ts=4 :
 * =============================================================================
 * Rock The Vote Extended
 * Creates a map vote when the required number of players have requested one.
 *
 * Rock The Vote Extended (C)2012-2013 Powerlord (Ross Bemrose)
 * SourceMod (C)2004-2007 AlliedModders LLC.  All rights reserved.
 * =============================================================================
 *
 * This program is free software; you can redistribute it and/or modify it under
 * the terms of the GNU General Public License, version 3.0, as published by the
 * Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more
 * details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * As a special exception, AlliedModders LLC gives you permission to link the
 * code of this program (as well as its derivative works) to "Half-Life 2," the
 * "Source Engine," the "SourcePawn JIT," and any Game MODs that run on software
 * by the Valve Corporation.  You must obey the GNU General Public License in
 * all respects for all other code used.  Additionally, AlliedModders LLC grants
 * this exception to all derivative works.  AlliedModders LLC defines further
 * exceptions, found in LICENSE.txt (as of this writing, version JULY-31-2007),
 * or <http://www.sourcemod.net/license.php>.
 *
 * Version: $Id$
 */

#include <sourcemod>
#include <mapchooser>
#include <nextmap>
#include <utilshelper>
#include <multicolors>
#include <sdktools_functions>
#include <sdktools_hooks>

#pragma semicolon 1
#pragma newdecls required

#undef REQUIRE_PLUGIN
#tryinclude <AFKManager>
#tryinclude <PlayerManager>
#define REQUIRE_PLUGIN

#define RTVE_VERSION "1.13.3"

// AFKManager has no forward: how often the AFK players are re-evaluated
#define RTV_AFK_RECOUNT_INTERVAL 10.0

// Voter eligibility: sampling period of the movement / query retry checks
#define RTV_ELIG_TICK 1.0
// Moves longer than this between two samples are teleports / respawns, not walking
#define RTV_ELIG_MAX_STEP 600.0
// Any client cvar works: only the fact that the client answers matters
#define RTV_ELIG_QUERY_CVAR "cl_cmdrate"
#define RTV_ELIG_BYPASS "sm_rtv_eligibility_bypass"
#define RTV_ELIG_MOVE_BUTTONS (IN_FORWARD | IN_BACK | IN_MOVELEFT | IN_MOVERIGHT)

enum RTVIneligibility
{
	Inelig_None = 0,
	Inelig_Query,	// Did not answer the cvar query yet
	Inelig_Time,	// Not connected for long enough
	Inelig_Move		// Did not walk enough while alive on a team
};

public Plugin myinfo =
{
	name = "Rock The Vote Extended",
	author = "Powerlord and AlliedModders LLC",
	description = "Provides RTV Map Voting",
	version = RTVE_VERSION,
	url = "https://forums.alliedmods.net/showthread.php?t=156974"
};

ConVar g_Cvar_Needed;
ConVar g_Cvar_MinPlayers;
ConVar g_Cvar_InitialDelay;
ConVar g_Cvar_Interval;
ConVar g_Cvar_ChangeTime;
ConVar g_Cvar_RTVPostVoteAction;
ConVar g_Cvar_RTVAutoDisable;
ConVar g_Cvar_AFKTime;
ConVar g_Cvar_Needed_NoSteam;
ConVar g_Cvar_EligQuery;
ConVar g_Cvar_EligQueryRetry;
ConVar g_Cvar_EligTime;
ConVar g_Cvar_EligDistance;
ConVar g_Cvar_EligDistancePerMap;
ConVar g_Cvar_EligLogInterval;

/* Voter eligibility state. Reset when a new client connects (OnClientConnected, or a new userid
   in OnClientPutInServer), not in OnClientDisconnect: SourceMod also calls it for every client on
   a map change (engine: CGameClient::Inactivate -> RemoveClientFromGame -> ClientDisconnect).
   With sm_rtv_eligibility_distance_per_map the distance (and so the eligibility) is reset on map start. */
int g_iEligUserId[MAXPLAYERS+1];
bool g_bEligible[MAXPLAYERS+1];			// All criteria met: eligible until disconnect (or map end with the per-map distance)
bool g_bEligPreviousMap[MAXPLAYERS+1];	// Was eligible on a previous map of this connection (per-map distance only)
bool g_bEligQueryOk[MAXPLAYERS+1];
char g_sEligQueryAnswer[MAXPLAYERS+1][32];	// Answer to the cvar query, logged to tell bots from real clients
float g_fEligQuerySent[MAXPLAYERS+1];
float g_fEligDistance[MAXPLAYERS+1];
bool g_bEligHasPos[MAXPLAYERS+1];
float g_vEligLastPos[MAXPLAYERS+1][3];
bool g_bEligMoveInput[MAXPLAYERS+1];
float g_fEligLastLog[MAXPLAYERS+1];

bool g_CanRTV = false;			// True if RTV loaded maps and is active.
bool g_RTVAllowed = false;		// True if RTV is available to players. Used to delay rtv votes.
int g_Voters = 0;				// Total voters connected. Doesn't include fake clients.
int g_Votes = 0;				// Total number of "say rtv" votes
int g_VotesNeeded = 0;			// Necessary votes before map vote begins. (voters * percent_needed)
bool g_Voted[MAXPLAYERS+1] = {false, ...};

bool g_InChange = false;
Handle g_hDelayRTVTimer = null;

bool g_bPlugin_PM = false;
bool g_bPlugin_AFK = false;

public void OnPluginStart()
{
	LoadTranslations("mapchooser_extended.phrases");

	g_Cvar_Needed = CreateConVar("sm_rtv_needed", "0.65", "Percentage of Steam players added to rockthevote calculation (Def 65%)", 0, true, 0.05, true, 1.0);
	g_Cvar_MinPlayers = CreateConVar("sm_rtv_minplayers", "0", "Number of players required before RTV will be enabled.", 0, true, 0.0, true, float(MAXPLAYERS));
	g_Cvar_InitialDelay = CreateConVar("sm_rtv_initialdelay", "30.0", "Time (in seconds) before first RTV can be held", 0, true, 0.00);
	g_Cvar_Interval = CreateConVar("sm_rtv_interval", "240.0", "Time (in seconds) after a failed RTV before another can be held", 0, true, 0.00);
	g_Cvar_ChangeTime = CreateConVar("sm_rtv_changetime", "0", "When to change the map after a succesful RTV: 0 - Instant, 1 - RoundEnd, 2 - MapEnd", _, true, 0.0, true, 2.0);
	g_Cvar_RTVPostVoteAction = CreateConVar("sm_rtv_postvoteaction", "0", "What to do with RTV's after a mapvote has completed. 0 - Allow, success = instant change, 1 - Deny", _, true, 0.0, true, 1.0);
	g_Cvar_RTVAutoDisable = CreateConVar("sm_rtv_autodisable", "0", "Automatically disable RTV when map time is over.", _, true, 0.0, true, 1.0);
	g_Cvar_AFKTime = CreateConVar("sm_rtv_afk_time", "180", "AFK Time in seconds after which a player is not counted in the rtv ratio");
	g_Cvar_Needed_NoSteam = CreateConVar("sm_rtv_needed_nosteam", "0.45", "Percentage of No-Steam players added to rockthevote calculation (Def 45%)", 0, true, 0.05, true, 1.0);
	g_Cvar_EligQuery = CreateConVar("sm_rtv_eligibility_query", "0", "Only clients that answered a cvar query sent on connect can rtv (blocks fake clients). 0 - Disabled, 1 - Enabled", _, true, 0.0, true, 1.0);
	g_Cvar_EligQueryRetry = CreateConVar("sm_rtv_eligibility_query_retry", "10", "Time (in seconds) before the cvar query is sent again to a client that did not answer", _, true, 1.0);
	g_Cvar_EligTime = CreateConVar("sm_rtv_eligibility_time", "0", "Time (in seconds) a client must be connected before being able to rtv. 0 - Disabled", _, true, 0.0);
	g_Cvar_EligDistance = CreateConVar("sm_rtv_eligibility_distance", "0", "Distance (in units) a client must walk alive on a team before being able to rtv. 0 - Disabled", _, true, 0.0);
	g_Cvar_EligDistancePerMap = CreateConVar("sm_rtv_eligibility_distance_per_map", "1", "The distance of sm_rtv_eligibility_distance must be walked again on each map. 0 - Kept until disconnect, 1 - Reset on each map", _, true, 0.0, true, 1.0);
	g_Cvar_EligLogInterval = CreateConVar("sm_rtv_eligibility_log_interval", "60", "Minimum time (in seconds) between two logs of a refused rtv for the same client. 0 - Log every refusal", _, true, 0.0);

	RegConsoleCmd("sm_rtv", Command_RTV);

	RegAdminCmd("sm_forcertv", Command_ForceRTV, ADMFLAG_CHANGEMAP, "Force an RTV vote");
	RegAdminCmd("sm_disablertv", Command_DisableRTV, ADMFLAG_CHANGEMAP, "Disable the RTV command");
	RegAdminCmd("sm_enablertv", Command_EnableRTV, ADMFLAG_CHANGEMAP, "Enable the RTV command");
	RegAdminCmd("sm_debugrtv", Command_DebugRTV, ADMFLAG_CHANGEMAP, "Check the current RTV calculation");

	HookEvent("player_team", OnPlayerChangedTeam, EventHookMode_PostNoCopy);

	// Not tied to the map: the eligibility state survives map changes
	CreateTimer(RTV_ELIG_TICK, Timer_Eligibility, _, TIMER_REPEAT);

	AutoExecConfig(true, "rtv");
}

public void OnAllPluginsLoaded()
{
	g_bPlugin_AFK = LibraryExists("AFKManager");
	g_bPlugin_PM = LibraryExists("PlayerManager");
}
public void OnLibraryRemoved(const char[] name)
{
	if (StrEqual(name, "AFKManager"))
		g_bPlugin_AFK = false;
	else if (StrEqual(name, "PlayerManager"))
		g_bPlugin_PM = false;
}
public void OnLibraryAdded(const char[] name)
{
	if (StrEqual(name, "AFKManager"))
		g_bPlugin_AFK = true;
	else if (StrEqual(name, "PlayerManager"))
		g_bPlugin_PM = true;
}

public void OnMapStart()
{
	g_Voters = 0;
	g_VotesNeeded = 0;
	g_InChange = false;

	/* The delay timer uses TIMER_FLAG_NO_MAPCHANGE, so SourceMod already
	   destroyed it during the map change without running Timer_DelayRTV.
	   Just drop the stale handle here - calling KillTimer() on it would log
	   an "Invalid timer handle" error. */
	g_hDelayRTVTimer = null;

	/* Clear any votes carried over from the previous map. Clients that stay
	   connected across a map change keep their g_Voted[] flag otherwise, which
	   locks them out of RTV and makes g_Votes go negative on disconnect. */
	ResetRTV();

	// Positions from the previous map mean nothing on this one
	bool bDistancePerMap = g_Cvar_EligDistancePerMap.BoolValue && g_Cvar_EligDistance.FloatValue > 0.0;
	for (int i = 1; i <= MaxClients; i++)
	{
		g_bEligHasPos[i] = false;
		g_bEligMoveInput[i] = false;

		// Measured on 2026-11-18: the RTV bots walk up to ~1400 u per map, a real player 1500 u in a few seconds
		if (bDistancePerMap)
		{
			if (g_bEligible[i])
				g_bEligPreviousMap[i] = true;

			g_fEligDistance[i] = 0.0;
			g_bEligible[i] = false;
		}
	}

	/* Handle late load */
	for (int i=1; i<=MaxClients; i++)
	{
		if (IsClientInGame(i))
		{
			OnClientPutInServer(i);
		}
	}

	CreateTimer(RTV_AFK_RECOUNT_INTERVAL, Timer_RecountAFK, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

// A player going AFK (or coming back) changes the voters without any event
public Action Timer_RecountAFK(Handle timer)
{
	if (g_bPlugin_AFK)
		UpdateRTV();

	return Plugin_Continue;
}

public void OnMapEnd()
{
	g_CanRTV = false;
	g_RTVAllowed = false;
}

public void OnConfigsExecuted()
{
	g_CanRTV = true;
	g_RTVAllowed = false;
	KillDelayRTVTimer();
	g_hDelayRTVTimer = CreateTimer(g_Cvar_InitialDelay.FloatValue, Timer_DelayRTV, _, TIMER_FLAG_NO_MAPCHANGE);
}

void KillDelayRTVTimer()
{
	if (g_hDelayRTVTimer != null)
	{
		delete g_hDelayRTVTimer;
	}
}

// Only called for a new connection, not on a map change
public void OnClientConnected(int client)
{
	ResetEligibility(client);
	g_iEligUserId[client] = GetClientUserId(client);
}

public void OnClientPutInServer(int client)
{
	// Also called again after a map change: keep the state of the same client (same userid)
	int userid = GetClientUserId(client);
	if (g_iEligUserId[client] != userid)
	{
		ResetEligibility(client);
		g_iEligUserId[client] = userid;
	}

	if (g_Cvar_EligQuery.BoolValue && !g_bEligQueryOk[client] && !IsFakeClient(client))
		SendEligibilityQuery(client);

	UpdateRTV();
}

public void OnClientDisconnect(int client)
{
	// Its vote is dropped by the recount, which also skips it: the client is still in game during this forward
	g_Voted[client] = false;
	// No eligibility reset here: this forward also runs on every map change
	UpdateRTV(client);
}

void ResetEligibility(int client)
{
	g_bEligible[client] = false;
	g_bEligPreviousMap[client] = false;
	g_bEligQueryOk[client] = false;
	g_sEligQueryAnswer[client][0] = '\0';
	g_fEligQuerySent[client] = 0.0;
	g_fEligDistance[client] = 0.0;
	g_bEligHasPos[client] = false;
	g_bEligMoveInput[client] = false;
	g_fEligLastLog[client] = 0.0;
}

bool IsEligibilityEnabled()
{
	return g_Cvar_EligQuery.BoolValue || g_Cvar_EligTime.FloatValue > 0.0 || g_Cvar_EligDistance.FloatValue > 0.0;
}

void SendEligibilityQuery(int client)
{
	g_fEligQuerySent[client] = GetEngineTime();
	QueryClientConVar(client, RTV_ELIG_QUERY_CVAR, OnEligibilityQueryReply, GetClientUserId(client));
}

/* Any answer (even "cvar not found") proves the client handles the query. The first RTV bots never
   answered; since 2026-11-15 they do, so the answer is kept for the refusal log. */
public void OnEligibilityQueryReply(QueryCookie cookie, int client, ConVarQueryResult result, const char[] cvarName, const char[] cvarValue, any userid)
{
	if (GetClientOfUserId(userid) != client)
		return;

	g_bEligQueryOk[client] = true;
	if (result == ConVarQuery_Okay)
		FormatEx(g_sEligQueryAnswer[client], sizeof(g_sEligQueryAnswer[]), "%s=%s", cvarName, cvarValue);
	else
		FormatEx(g_sEligQueryAnswer[client], sizeof(g_sEligQueryAnswer[]), "result %d", view_as<int>(result));
}

// First criterion the client does not meet yet, regardless of the admin bypass
RTVIneligibility GetRTVIneligibility(int client)
{
	if (g_bEligible[client])
		return Inelig_None;

	if (g_Cvar_EligQuery.BoolValue && !g_bEligQueryOk[client])
		return Inelig_Query;

	if (GetClientTime(client) < g_Cvar_EligTime.FloatValue)
		return Inelig_Time;

	if (g_fEligDistance[client] < g_Cvar_EligDistance.FloatValue)
		return Inelig_Move;

	return Inelig_None;
}

bool IsRTVEligible(int client)
{
	if (g_bEligible[client] || !IsEligibilityEnabled())
		return true;

	if (CheckCommandAccess(client, RTV_ELIG_BYPASS, ADMFLAG_GENERIC, true))
		return true;

	return GetRTVIneligibility(client) == Inelig_None;
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse, const float vel[3], const float angles[3], int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2])
{
	// Only movement driven by the player counts: trains, pushes and teleports move AFK players too
	if (buttons & RTV_ELIG_MOVE_BUTTONS)
		g_bEligMoveInput[client] = true;
}

void TrackEligibilityMovement(int client)
{
	if (!IsPlayerAlive(client) || GetClientTeam(client) <= 1)
	{
		g_bEligHasPos[client] = false;
		g_bEligMoveInput[client] = false;
		return;
	}

	float vPos[3];
	GetClientAbsOrigin(client, vPos);

	if (g_bEligHasPos[client] && g_bEligMoveInput[client])
	{
		float fStep = GetVectorDistance(vPos, g_vEligLastPos[client]);
		if (fStep <= RTV_ELIG_MAX_STEP)
			g_fEligDistance[client] += fStep;
	}

	g_vEligLastPos[client] = vPos;
	g_bEligHasPos[client] = true;
	g_bEligMoveInput[client] = false;
}

public Action Timer_Eligibility(Handle timer)
{
	if (!IsEligibilityEnabled())
		return Plugin_Continue;

	bool bQuery = g_Cvar_EligQuery.BoolValue;
	bool bMove = g_Cvar_EligDistance.FloatValue > 0.0;
	float fNow = GetEngineTime();
	bool bChanged = false;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (g_bEligible[i] || !IsClientInGame(i) || IsFakeClient(i))
			continue;

		// The query or its answer can be lost: send it again until the client answers
		if (bQuery && !g_bEligQueryOk[i] && fNow - g_fEligQuerySent[i] >= g_Cvar_EligQueryRetry.FloatValue)
			SendEligibilityQuery(i);

		if (bMove)
			TrackEligibilityMovement(i);

		if (GetRTVIneligibility(i) == Inelig_None)
		{
			g_bEligible[i] = true;
			bChanged = true;
		}
	}

	// A new voter changes the votes needed
	if (bChanged)
		UpdateRTV();

	return Plugin_Continue;
}

void ReplyNotEligible(int client, RTVIneligibility reason)
{
	char sReason[16];
	switch (reason)
	{
		case Inelig_Query:
		{
			strcopy(sReason, sizeof(sReason), "query");
			CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Not Eligible Query");
		}
		case Inelig_Time:
		{
			strcopy(sReason, sizeof(sReason), "time");
			int iLeft = RoundToCeil(g_Cvar_EligTime.FloatValue - GetClientTime(client));
			CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Not Eligible Time", iLeft < 1 ? 1 : iLeft);
		}
		case Inelig_Move:
		{
			strcopy(sReason, sizeof(sReason), "move");
			CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Not Eligible Move");
		}
	}

	float fNow = GetEngineTime();
	if (g_fEligLastLog[client] > 0.0 && fNow - g_fEligLastLog[client] < g_Cvar_EligLogInterval.FloatValue)
		return;

	g_fEligLastLog[client] = fNow;

	char sIP[64];
	GetClientIP(client, sIP, sizeof(sIP));
	LogMessage("RTV refused for \"%L\" (ip %s): missing %s (query %s, connected %.0fs, distance %.0f)",
		client, sIP, sReason, g_bEligQueryOk[client] ? g_sEligQueryAnswer[client] : "no answer", GetClientTime(client), g_fEligDistance[client]);
}

public void OnPlayerChangedTeam(Event event, const char[] name, bool dontBroadcast)
{
	// player_team is fired before the player actually changes team
	RequestFrame(Frame_UpdateRTV);
}

public void Frame_UpdateRTV(any data)
{
	UpdateRTV();
}

// Players counted for RTV: eligible humans that are not AFK. With PlayerManager spectators count too,
// without it only players on a team count.
bool IsRTVVoter(int client)
{
	if (!IsClientInGame(client) || IsFakeClient(client))
		return false;

	/* With the per-map distance a player that was eligible on a previous map stays counted
	   (but cannot vote before moving again): otherwise at map start the ratio would only count
	   the first few players that moved, and they could pass the rtv alone. */
	if (!IsRTVEligible(client) && !g_bEligPreviousMap[client])
		return false;

#if defined _AFKManager_Included
	if (g_bPlugin_AFK && GetClientIdleTime(client) >= g_Cvar_AFKTime.IntValue)
		return false;
#endif

#if defined _PlayerManager_included
	if (g_bPlugin_PM)
		return true;
#endif

	return GetClientTeam(client) > 1;
}

// With PlayerManager the voters are split between Steam and No-Steam, without it they all count as Steam.
void CountRTVVoters(int &votersSteam, int &votersNoSteam, int ignoreClient = 0)
{
	votersSteam = 0;
	votersNoSteam = 0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (i == ignoreClient || !IsRTVVoter(i))
			continue;

#if defined _PlayerManager_included
		if (g_bPlugin_PM)
		{
			if (PM_IsPlayerSteam(i))
				votersSteam++;
			else
				votersNoSteam++;
			continue;
		}
#endif

		votersSteam++;
	}
}

// Votes needed for these voters (at least 1), neededSteam/neededNoSteam give the detail for sm_debugrtv
int GetVotesNeeded(int votersSteam, int votersNoSteam, int &neededSteam, int &neededNoSteam)
{
	if (g_bPlugin_PM)
	{
		neededSteam = RoundToFloor(float(votersSteam) * g_Cvar_Needed.FloatValue);
		neededNoSteam = RoundToFloor(float(votersNoSteam) * g_Cvar_Needed_NoSteam.FloatValue);
	}
	else
	{
		neededSteam = RoundToCeil(float(votersSteam + votersNoSteam) * g_Cvar_Needed.FloatValue);
		neededNoSteam = 0;
	}

	int needed = neededSteam + neededNoSteam;
	return needed < 1 ? 1 : needed;
}

// g_Voters / g_VotesNeeded for the players in game now
void RecountRTV(int ignoreClient = 0)
{
	int iVotersSteam, iVotersNoSteam, iNeededSteam, iNeededNoSteam;
	CountRTVVoters(iVotersSteam, iVotersNoSteam, ignoreClient);

	g_Voters = iVotersSteam + iVotersNoSteam;
	g_VotesNeeded = GetVotesNeeded(iVotersSteam, iVotersNoSteam, iNeededSteam, iNeededNoSteam);

	// Only the votes of the voters count: a player who voted then moved to spectator or went AFK
	// gets their vote back if they become a voter again
	g_Votes = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (i != ignoreClient && g_Voted[i] && IsRTVVoter(i))
			g_Votes++;
	}
}

void UpdateRTV(int ignoreClient = 0)
{
	RecountRTV(ignoreClient);

	if (!g_CanRTV)
	{
		return;
	}

	if (g_Votes && g_Voters && g_Votes >= g_VotesNeeded && RTVAllowed())
	{
		if (g_Cvar_RTVPostVoteAction.IntValue == 1 && HasEndOfMapVoteFinished())
		{
			return;
		}

		StartRTV();
	}
}

public void OnClientSayCommand_Post(int client, const char[] command, const char[] sArgs)
{
	if (!g_CanRTV || !client)
	{
		return;
	}

	if (strcmp(sArgs, "rtv", false) == 0 || strcmp(sArgs, "rockthevote", false) == 0)
	{
		ReplySource old = SetCmdReplySource(SM_REPLY_TO_CHAT);

		AttemptRTV(client);

		SetCmdReplySource(old);
	}
}

public Action Command_RTV(int client, int args)
{
	if (!g_CanRTV || !client)
	{
		return Plugin_Handled;
	}

	AttemptRTV(client);

	return Plugin_Handled;
}

void AttemptRTV(int client)
{
	// A connected client that is not in game yet can still run sm_rtv:
	// replying to it would throw "Client is not in game".
	// A bot never votes (IsRTVVoter) and GetClientTime throws "Client is a bot"
	// when an admin makes one say rtv with sm_fakecommand.
	if (!client || !IsClientInGame(client) || IsFakeClient(client))
	{
		return;
	}

	if (!RTVAllowed() || (g_Cvar_RTVPostVoteAction.IntValue == 1 && HasEndOfMapVoteFinished()))
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Not Allowed");
		return;
	}

	if (!CanMapChooserStartVote())
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Started");
		return;
	}

	if (GetClientCount(true) < g_Cvar_MinPlayers.IntValue)
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Minimal Players Not Met");
		return;
	}

	if (!IsRTVEligible(client))
	{
		ReplyNotEligible(client, GetRTVIneligibility(client));
		return;
	}

	if (!IsRTVVoter(client))
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Not Voter");
		return;
	}

	// The AFK players may have changed since the last recount
	RecountRTV();

	if (g_Voted[client])
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Already Voted", g_Votes, g_VotesNeeded);
		return;
	}

	char name[MAX_NAME_LENGTH];
	GetClientName(client, name, sizeof(name));

	g_Votes++;
	g_Voted[client] = true;

	CPrintToChatAll("{green}[RTVE]{default} %t", "RTVE Requested", name, g_Votes, g_VotesNeeded);

	if (g_Votes >= g_VotesNeeded)
	{
		StartRTV();
	}
}

public Action Timer_DelayRTV(Handle timer)
{
	g_hDelayRTVTimer = null;
	g_RTVAllowed = true;
	CPrintToChatAll("{green}[RTVE]{default} %t", "RTVE Available");
	return Plugin_Continue;
}

void StartRTV()
{
	if (g_InChange)
	{
		return;
	}

	if (EndOfMapVoteEnabled() && HasEndOfMapVoteFinished())
	{
		/* Change right now then */
		char map[PLATFORM_MAX_PATH];
		if (GetNextMap(map, sizeof(map)))
		{
			GetMapDisplayNameOptimized(map, map, sizeof(map));

			CPrintToChatAll("{green}[RTVE]{default} %t", "RTVE Changing Maps", map);
			CreateTimer(5.0, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);
			g_InChange = true;

			ResetRTV();

			g_RTVAllowed = false;
		}
		return;
	}

	if (CanMapChooserStartVote())
	{
		MapChange when = view_as<MapChange>(g_Cvar_ChangeTime.IntValue);
		InitiateMapChooserVote(when);

		ResetRTV();

		g_RTVAllowed = false;

		KillDelayRTVTimer();
		g_hDelayRTVTimer = CreateTimer(g_Cvar_Interval.FloatValue, Timer_DelayRTV, _, TIMER_FLAG_NO_MAPCHANGE);
	}
}

void ResetRTV()
{
	g_Votes = 0;

	for (int i=1; i<=MAXPLAYERS; i++)
	{
		g_Voted[i] = false;
	}
}

public Action Timer_ChangeMap(Handle hTimer)
{
	g_InChange = false;

	LogMessage("RTV changing map manually");

	char map[PLATFORM_MAX_PATH];
	if (GetNextMap(map, sizeof(map)))
	{
		ForceChangeLevel(map, "RTV after mapvote");
	}

	return Plugin_Stop;
}

public Action Command_ForceRTV(int client, int args)
{
	if(!g_CanRTV)
		return Plugin_Handled;

	if (EndOfMapVoteEnabled() && HasEndOfMapVoteFinished())
	{
		/* Print who forced mapchange */
		char map[PLATFORM_MAX_PATH];
		if (GetNextMap(map, sizeof(map)))
		{
			GetMapDisplayNameOptimized(map, map, sizeof(map));
			LogAction(client, -1, "\"%L\" Forced RockTheVote.. Changing map!\nNextmap: %s", client, map);
		}

		StartRTV();
		return Plugin_Handled;
	}

	CShowActivity2(client, "{green}[RTVE]{olive} ", "{default}%t", "Vote Map Initiated");
	LogAction(client, -1, "\"%L\" Initiated a map vote. (Forced RockTheVote)", client);

	StartRTV();
	return Plugin_Handled;
}

public Action Command_DisableRTV(int client, int args)
{
	if (g_RTVAllowed)
	{
		CShowActivity2(client, "{green}[RTVE]{olive} ", "{default}%t", "RTVE Disabled Activity");
		LogAction(client, -1, "\"%L\" Disabled RockTheVote.", client);
	
		g_RTVAllowed = false;
		KillDelayRTVTimer();
	}
	else
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Already Disabled");
	}

	return Plugin_Handled;
}

public Action Command_EnableRTV(int client, int args)
{
	if(g_RTVAllowed)
	{
		CReplyToCommand(client, "{green}[RTVE]{default} %t", "RTVE Already Enabled");
		return Plugin_Handled;
	}

  	CShowActivity2(client, "{green}[RTVE]{olive} ", "{default}%t", "RTVE Enabled Activity");
	LogAction(client, -1, "\"%L\" Enabled RockTheVote.", client);

	g_RTVAllowed = true;

	return Plugin_Handled;
}

public Action Command_DebugRTV(int client, int args)
{
	if(!g_RTVAllowed)
	{
		CReplyToCommand(client, "{green}[RTVE]{default} RockTheVote is currently Disabled.");
		return Plugin_Handled;
	}

	// Same computation as UpdateRTV(), without touching the live counters
	int iVotersSteam, iVotersNoSteam, iVotesNeededSteam, iVotesNeededNoSteam;
	CountRTVVoters(iVotersSteam, iVotersNoSteam);
	int iVotesNeededTotal = GetVotesNeeded(iVotersSteam, iVotersNoSteam, iVotesNeededSteam, iVotesNeededNoSteam);

	CReplyToCommand(client, "{green}[RTVE]{default} Currently %d Players needed to start a RTV vote.", iVotesNeededTotal);
	if (g_bPlugin_PM)
	{
		CReplyToCommand(client, "{green}[RTVE]{default} Calculated on %d Active Steam Players * %.2f Ratio = %d", iVotersSteam, g_Cvar_Needed.FloatValue, iVotesNeededSteam);
		CReplyToCommand(client, "{green}[RTVE]{default} + on %d Active No Steam Players * %.2f Ratio = %d.", iVotersNoSteam, g_Cvar_Needed_NoSteam.FloatValue, iVotesNeededNoSteam);
	}

	if (IsEligibilityEnabled())
	{
		int iIneligible = 0, iCounted = 0;
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!IsClientInGame(i) || IsFakeClient(i) || IsRTVEligible(i))
				continue;

			iIneligible++;
			if (g_bEligPreviousMap[i])
				iCounted++;
		}
		CReplyToCommand(client, "{green}[RTVE]{default} %d players not eligible yet (%d not counted, %d eligible on a previous map and counted).", iIneligible, iIneligible - iCounted, iCounted);
	}

	return Plugin_Handled;
}

bool RTVAllowed()
{
	if(!g_RTVAllowed)
		return false;

	int time;
	if(g_Cvar_RTVAutoDisable.BoolValue && GetMapTimeLeft(time) && time == 0)
		return false;

	return true;
}
