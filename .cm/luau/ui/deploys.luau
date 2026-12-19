--!strict
-- Project panel: the newest deploys of every Repository of the Project, how many
-- Tickets in main wait for a deploy, and a Deploy button for a chosen Repository.
local M = {}

M.MAX_DEPLOYS = 3
-- The facts list at most this many undeployed Tickets; a full list may hide more.
M.MAX_UNDEPLOYED = 30

-- Maps a deploy state of the facts to a step state of the plan.
function M.stateOf(s: string): string
	if s == "passed" or s == "nothing_to_release" then
		return "done"
	end
	if s == "running" then
		return "running"
	end
	if s == "rolled_back" or s == "held" then
		return "failed"
	end
	if s == "cancelled" then
		return "skipped"
	end
	return "waiting"
end

local function plural(n: number, one: string, many: string): string
	return if n == 1 then `{n} {one}` else `{n} {many}`
end

-- One line of detail for a deploy step.
function M.detailOf(d: any): string
	local state = string.gsub(d.state or "", "_", " ")
	if d.state == "nothing_to_release" then
		local version = d.version or ""
		if version ~= "" then
			return `nothing to release, {version} is out already`
		end
		return "nothing to release"
	end
	return `{state}, {plural(d.tickets or 0, "Ticket", "Tickets")}`
end

function M.stepsOf(deploys: { any }): { any }
	local steps = {}
	for i, d in deploys do
		if i > M.MAX_DEPLOYS then
			break
		end
		local commit = string.sub(d.commit or "", 1, 7)
		table.insert(steps, { name = `#{d.id} {commit}`, state = M.stateOf(d.state), detail = M.detailOf(d) })
	end
	if #steps == 0 then
		table.insert(steps, { name = "No deploys yet", state = "waiting", detail = "" })
	end
	return steps
end

function M.summaryOf(r: any): string
	local repo = r.repository
	local waiting = #(r.undeployed or {})
	local count = if waiting >= M.MAX_UNDEPLOYED
		then `{M.MAX_UNDEPLOYED} or more Tickets`
		else plural(waiting, "Ticket", "Tickets")
	local line = `**{repo.name}**: {count} in main wait for a deploy.`
	if not repo.deploy_command then
		line ..= " _No confirmed deploy command._"
	end
	return line
end

-- Names of the Repositories that can be deployed (a confirmed deploy command).
function M.choicesOf(f: any): { string }
	local choices: { string } = {}
	for _, r in f.repositories or {} do
		if r.repository.deploy_command then
			table.insert(choices, r.repository.name)
		end
	end
	return choices
end

function M.view(f: any): { any }
	local plan: { any } = { { kind = "title", text = "Deploys" } }
	for _, r in f.repositories or {} do
		table.insert(plan, { kind = "text", markdown = M.summaryOf(r) })
		table.insert(plan, { kind = "steps", steps = M.stepsOf(r.deploys or {}) })
	end
	local choices = M.choicesOf(f)
	if #choices > 0 then
		table.insert(plan, {
			kind = "form",
			fields = { { id = "repo", label = "Repository", type = "choice", default = choices[1], choices = choices } },
		})
		table.insert(plan, { kind = "button", id = "ship", label = "Deploy", confirm = true })
	else
		table.insert(plan, { kind = "text", markdown = "No Repository has a confirmed deploy command." })
	end
	return plan
end

function M.on_ship(f: any, form: any): { any }
	local repo = form and form.repo
	for _, name in M.choicesOf(f) do
		if name == repo then
			return { { kind = "deploy", repo = name } }
		end
	end
	return { { kind = "notice", text = `Cannot deploy {tostring(repo)}: no confirmed deploy command.` } }
end

return M
