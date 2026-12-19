--!strict
local panel = require("ui/deploys")

local function repo(name: string, confirmed: boolean, deploys: { any }, undeployed: { any }): any
	return {
		repository = { id = name, name = name, main = "main", base_branch = "main", deploy_command = confirmed, run_command = false },
		deploy = { last_passed = "", held = false, fails_in_row = 0 },
		deploys = deploys,
		undeployed = undeployed,
	}
end

local function dep(id: number, state: string): any
	return { id = id, state = state, commit = "abcdef0123456", tickets = 2, reason = "", version = "", created_at = 0 }
end

local function facts(): any
	return {
		repositories = {
			repo("hermes-mobile", false, {}, { { ticket = "r1#01", title = "a" } }),
			repo("hermes-mobile-push-gateway", true, { dep(14, "passed"), dep(12, "rolled_back"), dep(11, "rolled_back") }, {}),
		},
	}
end

local T = {}

function T.test_state_mapping()
	assert(panel.stateOf("passed") == "done")
	assert(panel.stateOf("nothing_to_release") == "done")
	assert(panel.stateOf("running") == "running")
	assert(panel.stateOf("rolled_back") == "failed")
	assert(panel.stateOf("held") == "failed")
	assert(panel.stateOf("cancelled") == "skipped")
	assert(panel.stateOf("waiting") == "waiting")
	assert(panel.stateOf("something_new") == "waiting")
end

function T.test_steps_limit_and_empty()
	local many = { dep(5, "passed"), dep(4, "passed"), dep(3, "held"), dep(2, "passed") }
	local steps = panel.stepsOf(many)
	assert(#steps == 3)
	assert(steps[1].name == "#5 abcdef0")
	assert(steps[3].state == "failed")
	local none = panel.stepsOf({})
	assert(#none == 1 and none[1].name == "No deploys yet")
end

function T.test_detail_nothing_to_release()
	local d = dep(7, "nothing_to_release")
	d.version = "1.4.0"
	assert(panel.detailOf(d) == "nothing to release, 1.4.0 is out already")
	assert(panel.detailOf(dep(8, "rolled_back")) == "rolled back, 2 Tickets")
end

function T.test_view()
	local plan = panel.view(facts())
	assert(plan[1].kind == "title")
	assert(plan[2].kind == "text")
	assert(string.find(plan[2].markdown, "1 Ticket in main", 1, true))
	assert(string.find(plan[2].markdown, "No confirmed deploy command", 1, true))
	assert(not string.find(plan[4].markdown, "No confirmed", 1, true))
	assert(#plan[5].steps == 3 and plan[5].steps[2].state == "failed")
	local form = plan[6]
	assert(form.kind == "form" and #form.fields[1].choices == 1)
	assert(form.fields[1].default == "hermes-mobile-push-gateway")
	assert(plan[7].kind == "button" and plan[7].id == "ship" and plan[7].confirm == true)
	assert(panel.on_ship ~= nil)
end

local function waitingTickets(n: number): { any }
	local list = {}
	for i = 1, n do
		table.insert(list, { ticket = `r1#{i}`, title = "t" })
	end
	return list
end

function T.test_summary_full_undeployed_list()
	local full = panel.summaryOf(repo("hermes-mobile", true, {}, waitingTickets(30)))
	assert(full == "**hermes-mobile**: 30 or more Tickets in main wait for a deploy.")
	local below = panel.summaryOf(repo("hermes-mobile", true, {}, waitingTickets(29)))
	assert(below == "**hermes-mobile**: 29 Tickets in main wait for a deploy.")
	local one = panel.summaryOf(repo("hermes-mobile", true, {}, waitingTickets(1)))
	assert(one == "**hermes-mobile**: 1 Ticket in main wait for a deploy.")
end

function T.test_view_no_deployable_repo()
	local f = { repositories = { repo("hermes-mobile", false, {}, {}) } }
	for _, e in panel.view(f) do
		assert(e.kind ~= "button" and e.kind ~= "form")
	end
end

function T.test_on_ship_deploys_chosen_repo()
	local actions = panel.on_ship(facts(), { repo = "hermes-mobile-push-gateway" })
	assert(#actions == 1)
	assert(actions[1].kind == "deploy" and actions[1].repo == "hermes-mobile-push-gateway")
end

function T.test_on_ship_refuses_unconfirmed_repo()
	local actions = panel.on_ship(facts(), { repo = "hermes-mobile" })
	assert(#actions == 1 and actions[1].kind == "notice")
end

return T
