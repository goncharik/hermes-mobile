Deploys of hermes-mobile and the push gateway

Write the panel `.cm/luau/ui/deploys.luau` of the Repository hermes-mobile (a Project panel: it gets the facts of every Repository of the Project).

Goal: A Project panel that shows, for each Repository of the Project (hermes-mobile and hermes-mobile-push-gateway): the 3 newest deploys with their state, how many Tickets in main still wait for a deploy, and a note when there is no confirmed deploy command. At the bottom it has a Repository choice and a Deploy button that asks before it deploys. Add a ui/deploys_test.luau that tests the state mapping and the deploy action.

Why the Foreman proposes it: The person asked for the push gateway deploy on 2026-12-16 («lets fix deploy of hermes mobile push gateway») and again on 2026-12-17 («deploy the push gateway»), and asked to publish builds on 15 and 16 Dec. Push gateway deploys #11 and #12 were rolled back before #14 passed. Neither Repository has a panel now.

How:
1. Read `cm luau guide` first: the facts a panel gets, its plan elements, the actions and the sandbox.
2. Put the logic in functions of the module and test them in `.cm/luau/ui/deploys_test.luau` (`test_*` functions on hand-made facts).
3. Before you finish, run `cm luau check 1 ui/deploys.luau` in your working folder: the Merge train's check and the panel's `view` on the live facts. Fix every problem it names.
4. Change nothing outside `.cm/luau/`.

Criteria: `cm luau check 1 ui/deploys.luau` says `ok`; the panel shows the goal on the live facts; every button has its `on_<id>` handler.

A draft from the Foreman, checked on the live facts; start from it and change what the goal needs:

```luau
--!strict
local M = {}

local function stateOf(s: string): string
	if s == "passed" or s == "nothing_to_release" then return "done" end
	if s == "running" then return "running" end
	if s == "rolled_back" or s == "held" then return "failed" end
	if s == "cancelled" then return "skipped" end
	return "waiting"
end

function M.view(f: any): { any }
	local plan: { any } = { { kind = "title", text = "Deploys" } }
	local choices: { string } = {}
	for _, r in f.repositories do
		local repo = r.repository
		local steps = {}
		for _, d in r.deploys do
			table.insert(steps, { name = `#{d.id} {string.sub(d.commit, 1, 7)}`, state = stateOf(d.state), detail = `{d.state}, {d.tickets} Tickets` })
		end
		if #steps == 0 then
			table.insert(steps, { name = "No deploys yet", state = "waiting", detail = "" })
		end
		local note = if repo.deploy_command then "" else " (no confirmed deploy command)"
		table.insert(plan, { kind = "text", markdown = `**{repo.name}**{note}: {#r.undeployed} Tickets in main wait for a deploy.` })
		table.insert(plan, { kind = "steps", steps = steps })
		if repo.deploy_command then
			table.insert(choices, repo.name)
		end
	end
	if #choices > 0 then
		table.insert(plan, { kind = "form", fields = { { id = "repo", label = "Repository", type = "choice", default = choices[1], choices = choices } } })
		table.insert(plan, { kind = "button", id = "ship", label = "Deploy", confirm = true })
	end
	return plan
end

function M.on_ship(_f: any, form: any): { any }
	return { { kind = "deploy", repo = form.repo } }
end

return M
```