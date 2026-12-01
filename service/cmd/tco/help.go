package main

// The knob explainer, toggled with '?' from the config screen. Plain
// language, one thought per knob, air between entries.

import "strings"

type helpItem struct{ term, desc string }
type helpSection struct {
	title string
	items []helpItem
}

var helpSections = []helpSection{
	{"Cluster", []helpItem{
		{"GCP project · Zone · Cluster · Substrate repo",
			"Where everything runs. The panel under these fields shows what already exists — existing pieces are reused, missing ones get created. Substrate repo is the checkout under test (v0.6.0 or later); the cluster itself is provisioned by setup-gcp from a substrate-gke checkout beside it (or $SUBSTRATE_GKE_REPO). kubectl credentials go to a kubeconfig of this tool's own, never yours."},
	}},
	{"Machines", []helpItem{
		{"Sandbox",
			"gVisor runs on any machine. microVM needs special machines (nested virtualization), so picking it shortens the machine list."},
		{"Machine type · Nodes",
			"The VMs that host the workers, with real monthly prices in the label."},
		{"Workers",
			"Slots that each run one awake agent. Having far more agents than workers is the whole point — sleeping agents don't need one."},
	}},
	{"Workload", []helpItem{
		{"Simulated agents",
			"How many agents share the pool. What each one does is the Workload field."},
		{"Workload",
			"'personal agent': a few chats plus ~40 quick check-ins a day, awake ~2% of the time, doing real memory and file work while awake. 'coding agent': the agent-session script from Substrate's own benchmark suite (substrate#1934) — every task is 20 steps (clone, install, build, fix a failing test, write tests, refactor, package), each costing the sandbox real CPU, memory, disk and network, with an LLM think gap before every step. Needs 1 GiB actors; set automatically."},
		{"Workload: one-ping",
			"The GluttonUser loop from Substrate's own benchmark suite, the workload behind the Sep 2026 Prow 200K run: a virtual user owns 20 actors and serves them one at a time — wake it with a ping, suspend it, wait 10 s, next actor. No memory, no work. It measures the bare switch cost and the control plane under churn; its 20:1 overcommit is a construction, not a result. Size the fleet as 20 agents per worker."},
		{"Workload: personal assistant",
			"The personal-assistant script from Substrate's benchmark suite (substrate#2230): one lap is one day of an always-on assistant — 30 chat messages in clusters, 26 heartbeats, crons, a morning briefing, a nightly memory sweep — with ~1 GiB resident and most awake time spent waiting on the model ('dwell', the worker held with no request). Played back-to-back at a fractional think scale (×0.02 = a day in ~30 min). Needs 1.5 GiB actors; set automatically."},
		{"tasks per agent-day · LLM think scale",
			"Coding agent only. Tasks per day sets how busy an agent is overall. Think scale stretches the script's 2–8 s think gaps (a fast model) — ×4 gives 8–32 s, closer to a real coding model; gaps are not time-compressed. Together they set the agent's idle share, which is what overcommit is made of."},
		{"suspend between steps",
			"Coding agent only. 'driver': the agent is put to sleep the instant a step ends and woken by the next one — what the upstream benchmark measures, and what a gateway could do when it knows the model is still thinking. 'idle': the idle wait decides, like today's production path; think gaps shorter than the wait keep the worker busy."},
		{"Time compression",
			"Fast-forward. ×6 squeezes a day of agent-life into 4 hours by shrinking the quiet gaps. Suspend and resume still take their real seconds, so high compression works the pool much harder than real life would — the fits/overload line under the form warns you. The final $ number is unaffected: it uses the measured suspend/resume times at the real pace."},
		{"Test length",
			"2m/5m proves the machinery works; 10m gives decent medians; 30m+ gives numbers worth quoting."},
		{"Idle wait",
			"How long an agent must stay quiet before it is put to sleep. Shorter packs tighter but risks suspending mid-conversation."},
	}},
	{"Money", []helpItem{
		{"Pricing",
			"On-demand, or 1-/3-year committed-use discounts (37% / 55% off). Only changes the math, never the run."},
		{"Provision for peaks",
			"Two lenses on the same question — pick the one you can check. '×N average': the busiest hour has N times the average activity (timezone-driven fleets). 'herd N%': N% of agents can wake at the same instant because schedules align (cron-heavy fleets); herd members are charged a full worker during the burst."},
	}},
	{"Mode", []helpItem{
		{"baseline",
			"The whole fleet runs for the whole test: one density and cost measurement."},
		{"load-test",
			"Finds the ceiling: start with 'wave start' agents, add 'wave step' more every 'wave window', until too many requests fail (refusals >5% or errors >2%). The last healthy wave is the most this pool can sustain. The wave fields only matter here — that's why they're dimmed in baseline mode."},
	}},
	{"The two panels under the form", []helpItem{
		{"estimated load (x/10)",
			"Predicts how busy the pool will be during THIS compressed run, calibrated against a measured baseline. 10 = fully busy on average. 6-9 is the sweet spot; above 10 the run will saturate and mostly measure queueing."},
		{"model preview",
			"Predicts the real-world $ per agent per month for your choices. The final card should land near it."},
	}},
}

// wrap breaks s into lines of at most w runes, on spaces.
func wrap(s string, w int) []string {
	var lines []string
	line := ""
	for _, word := range strings.Fields(s) {
		switch {
		case line == "":
			line = word
		case len(line)+1+len(word) <= w:
			line += " " + word
		default:
			lines = append(lines, line)
			line = word
		}
	}
	if line != "" {
		lines = append(lines, line)
	}
	return lines
}

func (a *App) viewHelp() string {
	width := a.width - 10
	if width < 40 {
		width = 64
	}
	if width > 78 {
		width = 78
	}

	var b strings.Builder
	b.WriteString(sTitle.Render(" What every knob means") + "\n")
	for _, sec := range helpSections {
		b.WriteString("\n" + sTitle.Render(" "+sec.title) + "\n")
		b.WriteString(sFaint.Render(" "+strings.Repeat("─", len(sec.title)+1)) + "\n")
		for _, it := range sec.items {
			b.WriteString("\n  " + sAccent.Render(it.term) + "\n")
			for _, l := range wrap(it.desc, width-6) {
				b.WriteString("      " + sSubtle.Render(l) + "\n")
			}
		}
	}
	b.WriteString("\n" + hints([][2]string{{"?/esc/q", "back"}, {"ctrl+c", "exit"}}))
	return b.String()
}
