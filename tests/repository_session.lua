local plugin_root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(plugin_root)
vim.o.columns = 160
vim.o.lines = 60
local notifications = {}
vim.notify = function(message) notifications[#notifications + 1] = message end
vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_NOSYSTEM = '1'
local root, remote, a, b
local function command(cwd, args)
  local cmd = { 'git', '-C', cwd }
  vim.list_extend(cmd, args)
  local result = vim.system(cmd, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout or '')
end
local function fixture()
root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
remote, a, b = root .. '/remote.git', root .. '/alice', root .. '/bob'
command(root, { 'init', '--bare', '--initial-branch=main', remote })
command(root, { 'clone', remote, a })
command(a, { 'config', 'user.name', 'Alice' })
command(a, { 'config', 'user.email', 'alice@example.test' })
vim.fn.writefile({ 'initial' }, a .. '/file.txt')
command(a, { 'add', '.' })
command(a, { 'commit', '-m', 'Initial' })
command(a, { 'push', '-u', 'origin', 'main' })
command(root, { 'clone', remote, b })
command(b, { 'config', 'user.name', 'Bob' })
command(b, { 'config', 'user.email', 'bob@example.test' })
end
local function equal(actual, expected, message)
  assert(vim.deep_equal(actual, expected), message .. '\nexpected ' .. vim.inspect(expected) .. '\nactual ' .. vim.inspect(actual))
end
local tests = {}
local function test(name, fn) tests[#tests + 1] = { name, fn } end
local git = require('mylazygit.git')
test('publication snapshot distinguishes tracking history with a differently named destination', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  assert(alice.push('origin', 'refs/heads/topic:refs/heads/team-topic'))
  vim.fn.writefile({ 'local' }, a .. '/local.txt'); assert(alice.stage('local.txt')); assert(alice.commit('Local only'))
  local snapshot = alice.publication_snapshot()
  equal(snapshot.target.ref, 'refs/heads/team-topic', 'Uses selected push destination')
  equal(snapshot.tracking_ref, 'refs/remotes/origin/team-topic', 'Uses full tracking ref')
  equal(snapshot.commits[1].publication, 'local-only', 'New commit is local-only relative to tracking history')
  equal(snapshot.commits[2].publication, 'published', 'Initial commit is confirmed in tracking history')
end)
test('publication remains unknown when a target or tracking evidence is absent', function()
  local alice = git.session(a)
  command(a, { 'config', '--unset', 'branch.main.remote' })
  local snapshot = alice.publication_snapshot()
  equal(snapshot.state, 'unknown', 'Absent upstream is unknown')
  equal(snapshot.commits[1].publication, 'unknown', 'Absent upstream never confirms a commit')
  command(a, { 'config', 'branch.main.remote', 'origin' })
  command(a, { 'update-ref', '-d', 'refs/remotes/origin/main' })
  snapshot = alice.publication_snapshot()
  equal(snapshot.state, 'unknown', 'Missing tracking ref is unknown')
  assert(snapshot.reason:find('missing', 1, true), 'Missing evidence has a reason')
  command(a, { 'config', 'remote.origin.pushurl', b })
  command(a, { 'fetch', 'origin' })
  snapshot = alice.publication_snapshot()
  equal(snapshot.state, 'unknown', 'Fetch tracking cannot describe a different push endpoint')
end)
test('publication fails closed on incomplete ancestry or a failed graph inspection', function()
  local alice = git.session(a)
  local initial = alice.repository_state().head
  vim.fn.writefile({ initial }, a .. '/.git/shallow')
  equal(alice.publication_snapshot().state, 'unknown', 'Shallow history cannot authorize a rewrite')
  vim.fn.delete(a .. '/.git/shallow')
  local original = vim.fn.systemlist
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'rev-list' then error('graph inspection unavailable') end
    return original(cmd)
  end
  local snapshot = alice.publication_snapshot()
  vim.fn.systemlist = original
  equal(snapshot.state, 'unknown', 'Failed inspection remains unknown')
  equal(snapshot.commits[1].publication, 'unknown', 'Failed inspection never confirms a commit')
  assert(snapshot.reason:find('inspect', 1, true), 'Failure gives a diagnostic')
end)
test('publication follows custom tracking mappings and refuses excluded or shared evidence', function()
  local alice = git.session(a)
  command(a, { 'remote', 'rename', 'origin', 'team/upstream' })
  command(a, { 'config', 'remote.team/upstream.fetch', '+refs/heads/team-*:refs/remotes/custom/*' })
  assert(alice.switch_create('topic'))
  assert(alice.push('team/upstream', 'refs/heads/topic:refs/heads/team-topic'))
  assert(alice.fetch('team/upstream'))
  local snapshot = alice.publication_snapshot()
  equal(snapshot.tracking_ref, 'refs/remotes/custom/topic', 'Slash remote and custom mapping honored')
  equal(snapshot.state, 'published', 'Mapped history confirms publication')
  command(a, { 'config', '--add', 'remote.team/upstream.fetch', '^refs/heads/team-topic' })
  equal(alice.publication_snapshot().state, 'unknown', 'Excluded branch does not imply publication')
  command(a, { 'config', '--unset-all', 'remote.team/upstream.fetch' })
  command(a, { 'config', 'remote.team/upstream.fetch', '+refs/heads/team-*:refs/remotes/custom/*' })
  assert(alice.remote_add('fork', b))
  command(a, { 'config', 'remote.fork.fetch', '+refs/heads/*:refs/remotes/custom/*' })
  equal(alice.publication_snapshot().state, 'unknown', 'Another remote can overwrite shared tracking evidence')
end)
test('publication selects the fork destination independently from pull history', function()
  local alice = git.session(a)
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', fork })
  assert(alice.remote_add('fork', fork))
  assert(alice.switch_create('topic'))
  assert(alice.push('origin', 'refs/heads/topic:refs/heads/team-topic'))
  command(a, { 'config', 'branch.topic.pushRemote', 'fork' })
  equal(alice.publication_snapshot().state, 'unknown', 'Pull history cannot confirm fork publication')
  local target = assert(alice.resolve_push_target({ inspect_remote = true })); target.confirmed = true
  assert(alice.push_target(target))
  equal(alice.publication_snapshot().state, 'published', 'Fork tracking confirms selected destination')
  equal(alice.publication_snapshot(assert(alice.resolve_pull_target())).state, 'published', 'Explicit pull target uses the shared classification')
end)
test('publication freshness records only observed target fetches and keeps cached history explicit', function()
  local alice, bob = git.session(a), git.session(b)
  equal(alice.publication_snapshot().freshness.state, 'unobserved', 'Pre-existing tracking has no plugin fetch evidence')
  assert(alice.remote_add('other', b)); assert(alice.fetch('other'))
  equal(alice.publication_snapshot().freshness.state, 'unobserved', 'Fetching another remote gives no target freshness')
  local completed
  alice.fetch_async('origin', function(ok) completed = ok end)
  assert(vim.wait(5000, function() return completed ~= nil end)); assert(completed)
  local snapshot = git.session(a).publication_snapshot()
  equal(snapshot.freshness.state, 'cached', 'Successful async target fetch is cached evidence')
  assert(snapshot.freshness.fetched_at, 'Fetch time is visible to callers')
  vim.fn.writefile({ 'teammate' }, b .. '/teammate.txt'); assert(bob.stage('teammate.txt')); assert(bob.commit('Teammate')); assert(bob.push('origin', 'main'))
  equal(alice.publication_snapshot().freshness.state, 'cached', 'Teammate advance cannot become live proof')
  command(a, { 'fetch', 'origin' })
  equal(alice.publication_snapshot().freshness.state, 'unobserved', 'External tracking change invalidates old evidence')
  assert(alice.fetch('origin'))
  local original = vim.fn.systemlist
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'fetch' then error('fetch unavailable') end
    return original(cmd)
  end
  equal(alice.fetch('origin'), false, 'Failed fetch remains a failure')
  vim.fn.systemlist = original
  snapshot = alice.publication_snapshot()
  equal(snapshot.freshness.state, 'failed', 'Latest fetch failure is explicit')
  assert(snapshot.freshness.fetched_at, 'Last successful target evidence remains available')
  equal(snapshot.state, 'published', 'Cached reachable history remains classification evidence')
end)
test('publication freshness does not assign a fetch time to a retained deleted target', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  assert(alice.push('origin', 'refs/heads/topic:refs/heads/topic'))
  assert(alice.fetch('origin'))
  equal(alice.publication_snapshot().freshness.state, 'cached', 'Fetched target is observed')
  command(b, { 'push', 'origin', '--delete', 'topic' })
  assert(alice.fetch('origin'))
  equal(alice.publication_snapshot().freshness.state, 'unobserved', 'Unpruned deleted ref was not freshly fetched')
  equal(alice.publication_snapshot().state, 'published', 'Retained tracking still describes cached publication evidence')
end)
test('publication HEAD classification is independent of display limit and rejects a stale selected target', function()
  local alice = git.session(a)
  local target = assert(alice.resolve_push_target())
  equal(alice.publication_snapshot(target, 0).state, 'published', 'HEAD classification does not depend on displayed commits')
  vim.fn.writefile({ 'later' }, a .. '/later.txt'); assert(alice.stage('later.txt')); assert(alice.commit('Later'))
  equal(alice.publication_snapshot(target).state, 'unknown', 'Stale explicit source does not authorize a rewrite')
  local current = assert(alice.resolve_push_target())
  command(a, { 'config', 'remote.origin.pushurl', b })
  equal(alice.publication_snapshot(current).state, 'unknown', 'Stale selected push endpoint is refused')
end)
test('publication cannot confirm history when HEAD inspection fails', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'local' }, a .. '/local.txt'); assert(alice.stage('local.txt')); assert(alice.commit('Local only'))
  local original = vim.fn.systemlist
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'rev-parse' and cmd[5] == '--verify' and cmd[6] == 'HEAD' then error('HEAD inspection unavailable') end
    return original(cmd)
  end
  local snapshot = alice.publication_snapshot()
  vim.fn.systemlist = original
  equal(snapshot.state, 'unknown', 'Missing pinned source is unknown')
  equal(snapshot.commits[1].publication, 'unknown', 'Missing HEAD cannot render local commit as confirmed')
  equal(snapshot.commits[2].publication, 'unknown', 'Missing HEAD cannot render previous commit as confirmed')
  assert(snapshot.reason, 'Missing HEAD has a diagnostic')
end)
test('publication fails closed on ownership and target configuration query failures', function()
  local alice = git.session(a)
  assert(alice.remote_add('other', remote))
  command(a, { 'config', 'remote.other.fetch', '+refs/heads/*:refs/remotes/origin/*' })
  equal(alice.publication_snapshot().state, 'unknown', 'Overlapping owner is normally unknown')
  local original = vim.fn.systemlist
  local function inspect_with_failure(key, invalid_key)
    vim.fn.systemlist = function(cmd)
      if type(cmd) == 'table' and cmd[4] == 'config' and cmd[6] == key then
        if invalid_key then return original({ 'git', 'config', '--get', 'invalid' }) end
        error('configuration inspection unavailable')
      end
      return original(cmd)
    end
    local snapshot = alice.publication_snapshot()
    vim.fn.systemlist = original
    equal(snapshot.state, 'unknown', 'Failed ' .. key .. ' cannot confirm publication')
    equal(snapshot.commits[1].publication, 'unknown', 'Failed config query keeps commit neutral')
    assert(snapshot.reason, 'Failed config query has a diagnostic')
  end
  inspect_with_failure('remote.other.fetch', false)
  inspect_with_failure('remote.other.fetch', true)
  command(a, { 'config', '--unset-all', 'remote.other.fetch' })
  equal(alice.publication_snapshot().state, 'published', 'Genuinely absent mapping is distinguished from inspection failure')
  inspect_with_failure('branch.main.pushRemote', false)
  inspect_with_failure('remote.pushDefault', true)
  inspect_with_failure('push.default', false)
end)
test('publication distinguishes a missing shorthand source tag from failed tag inspection', function()
  local alice = git.session(a)
  command(a, { 'config', 'remote.origin.push', 'main:refs/heads/main' })
  command(a, { 'tag', 'main' })
  equal(alice.publication_snapshot().state, 'unknown', 'Branch/tag source collision is refused')
  local original = vim.fn.systemlist
  local function failed_tag_snapshot()
    vim.fn.systemlist = function(cmd)
      if type(cmd) == 'table' and cmd[4] == 'show-ref' and cmd[#cmd] == 'refs/tags/main' then error('tag inspection unavailable') end
      return original(cmd)
    end
    local snapshot = alice.publication_snapshot()
    vim.fn.systemlist = original
    equal(snapshot.state, 'unknown', 'Failed source tag inspection cannot confirm publication')
    equal(snapshot.commits[1].publication, 'unknown', 'Failed source tag inspection keeps neutral commits')
    assert(snapshot.reason, 'Failed source tag inspection has a diagnostic')
  end
  failed_tag_snapshot()
  command(a, { 'tag', '-d', 'main' })
  equal(alice.publication_snapshot().state, 'published', 'Verified absent tag permits unambiguous shorthand')
  failed_tag_snapshot()
  equal(alice.log(1)[1].message, 'Initial', 'Failed snapshot inspection leaves history intact')
end)
test('publication target inspection cannot inherit stale missing-remote exit status', function()
  local alice = git.session(a)
  local opts = { remote = 'origin', ref = 'refs/heads/first', inspect_remote = true }
  local target = assert(alice.resolve_push_target(opts))
  equal(target.remote_exists, false, 'Verified remote absence permits deliberate first publication')
  local original = vim.fn.systemlist
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'ls-remote' and cmd[5] == '--exit-code' then
      original(cmd) -- Real missing destination exits 2; the launch exception must not inherit it.
      error('remote inspection unavailable')
    end
    return original(cmd)
  end
  local selected, reason = alice.resolve_push_target(opts)
  vim.fn.systemlist = original
  equal(selected, nil, 'Launcher failure is not verified destination absence')
  assert(reason:find('inspect', 1, true), 'Remote inspection failure has a diagnostic')
end)
test('publication target selection refuses failed remote enumeration in first-publication simple policy', function()
  local alice = git.session(a)
  assert(alice.remote_add('fork', remote))
  command(a, { 'config', '--unset', 'branch.main.remote' })
  command(a, { 'config', '--unset', 'branch.main.merge' })
  command(a, { 'config', 'branch.main.pushRemote', 'fork' })
  command(a, { 'config', 'push.default', 'simple' })
  equal(assert(alice.resolve_push_target()).remote, 'fork', 'Verified triangular policy permits deliberate first publication')
  local original = vim.fn.systemlist
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'remote' and #cmd == 4 then error('remote enumeration unavailable') end
    return original(cmd)
  end
  local selected, reason = alice.resolve_push_target()
  vim.fn.systemlist = original
  equal(selected, nil, 'Failed enumeration cannot establish the selected push policy')
  assert(reason:find('inspect', 1, true), 'Failed enumeration has a diagnostic')
end)
test('a running mutation rejects overlap across sessions but permits an independent linked worktree', function()
  local alice, alias = git.session(a), git.session(a .. '/.')
  local linked = root .. '/linked'
  command(a, { 'worktree', 'add', '-b', 'other', linked })
  local hooks = remote .. '/hooks'
  vim.fn.writefile({ '#!/bin/sh', 'touch "' .. root .. '/entered"', 'while test ! -e "' .. root .. '/release"; do sleep 0.01; done' }, hooks .. '/pre-receive')
  vim.fn.setfperm(hooks .. '/pre-receive', 'rwx------')
  vim.fn.writefile({ 'publication' }, a .. '/new.txt'); assert(alice.stage('new.txt')); assert(alice.commit('Publication'))
  local result
  command(a, { 'branch', 'candidate' })
  alice.push_async('origin', 'main', function(ok, output, outcome) result = { ok, outcome } end)
  assert(vim.wait(5000, function() return vim.fn.filereadable(root .. '/entered') == 1 end))
  local ok, output, outcome = alias.switch_create('overlap')
  equal(ok, false, 'Overlapping branch mutation refused')
  equal(outcome.status, 'rejected', 'Refusal has structured status')
  equal(outcome.state.running, 'push_async', 'Refusal identifies running mutation')
  vim.api.nvim_set_current_dir(a)
  equal(git.delete_branch('candidate'), false, 'Legacy alias cannot bypass same-worktree reservation')
  equal(alias.resolve_conflict('file.txt', { 'must not write' }), false, 'Conflict writer refuses before touching file')
  equal(vim.fn.readfile(a .. '/file.txt'), { 'initial' }, 'Busy conflict action leaves file intact')
  local ai = require('mylazygit.ai')
  local original_system = vim.fn.system
  vim.fn.system = function(cmd) if type(cmd) == 'table' and cmd[1] == 'curl' then error('Busy AI must not call network') end; return original_system(cmd) end
  ai.generate_commit_message(alias)
  vim.fn.system = original_system
  equal(alias.log(1)[1].message, 'Publication', 'Busy AI cannot change history')
  assert(git.session(linked).switch_create('independent'), 'Linked worktree can mutate independently')
  vim.fn.writefile({}, root .. '/release')
  assert(vim.wait(5000, function() return result ~= nil end))
  equal(result[1], true, 'Original publication succeeds')
  equal(result[2].status, 'success', 'Completion has structured status')
  assert(alias.switch_create('after'), 'Reservation released after completion')
end)
test('failed merge exposes current conflicts and recovery while rejecting unrelated mutations', function()
  local alice = git.session(a)
  assert(alice.switch_create('feature'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Feature'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'main' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Main'))
  local ok, output, result = alice.merge('feature')
  equal(ok, false, 'Conflicting merge fails')
  equal(result.state.operation, 'merge', 'Failed operation reports merge state')
  equal(result.changed, true, 'Failed operation records changed repository state')
  equal(result.recovery, { 'resolve conflicts and stage', 'merge --continue', 'merge --abort' }, 'Actual merge recovery available')
  equal(alice.switch_create('unrelated'), false, 'Unfinished merge rejects branch changes')
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local completed
  alice.recover('merge', 'continue', function(success, _, outcome) completed = { success, outcome } end)
  assert(vim.wait(5000, function() return completed end))
  equal(completed[1], true, 'Necessary recovery allowed')
  equal(completed[2].state.operation, nil, 'Completion clears interrupted operation')
  assert(alice.switch_create('usable'), 'Repository usable after recovery')
end)
test('dependent mutations reject stale HEAD or staged changes before applying their work', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'pending' }, a .. '/pending.txt'); assert(alice.stage('pending.txt'))
  local expected = alice.repository_state()
  assert(alice.commit('External commit'))
  vim.fn.writefile({ 'later' }, a .. '/later.txt'); assert(alice.stage('later.txt'))
  local ok, _, result = alice.mutate('dependent commit', function() return alice.commit('Stale commit') end, { expected = expected })
  equal(ok, false, 'Stale dependent commit refused')
  equal(result.status, 'rejected', 'Stale intent reported as rejection')
  equal(alice.log(1)[1].message, 'External commit', 'New history not committed by old intent')
  equal(alice.diff({ '--cached', '--name-only' }), { 'later.txt' }, 'New staged work remains intact')
end)
test('asynchronous launch and callback exceptions release reservations and cancellation reports current state', function()
  local alice = git.session(a)
  local original = vim.system
  vim.system = function() error('launcher unavailable') end
  local result
  alice.fetch_async('origin', function(ok, _, outcome) result = { ok, outcome } end)
  vim.system = original
  equal(result[1], false, 'Launcher failure reported')
  equal(result[2].status, 'failed', 'Launcher failure has structured outcome')
  assert(alice.switch_create('after-launch'), 'Launch failure releases reservation')
  local cancelled = select(3, alice.cancel_mutation('publication'))
  equal(cancelled.status, 'cancelled', 'Cancellation has structured outcome')
  equal(cancelled.changed, false, 'Cancellation changes no repository state')
  local complete = false
  alice.mutate_async('dependent chain', function(done)
    alice.fetch_async('origin', function() complete = true; error('dependent callback failed') end)
  end, function() end)
  assert(vim.wait(5000, function() return complete end))
  assert(alice.switch_create('after-callback'), 'Callback failure releases outer reservation')
end)
test('synchronous process waits reject reentrant mutations on the same session', function()
  local alice = git.session(a)
  local bin = root .. '/bin'; vim.fn.mkdir(bin, 'p')
  vim.fn.writefile({ '#!/bin/sh', 'touch "' .. root .. '/entered"', 'while test ! -e "' .. root .. '/release"; do sleep 0.01; done' }, bin .. '/gh')
  vim.fn.setfperm(bin .. '/gh', 'rwx------')
  local old_path = vim.env.PATH; vim.env.PATH = bin .. ':' .. old_path
  local original_wait, overlap = vim.fn.jobwait
  vim.fn.jobwait = function(jobs, ...)
    assert(vim.wait(5000, function() return vim.fn.filereadable(root .. '/entered') == 1 end), 'External job entered deterministic barrier')
    overlap = alice.switch_create('reentrant')
    vim.fn.writefile({}, root .. '/release')
    return original_wait(jobs, ...)
  end
  local ok = alice.create_pull_request({ title = 'Local only', head = 'main' })
  vim.env.PATH, vim.fn.jobwait = old_path, original_wait
  equal(ok, true, 'Held external process completes')
  equal(overlap, false, 'Event loop callback cannot borrow synchronous operation ownership')
  equal(alice.current_branch(), 'main', 'Reentrant branch change never happens')
end)
test('confirmed synchronization refuses a changed source commit before publishing', function()
  local alice = git.session(a)
  local target = assert(alice.resolve_push_target())
  local remote_before = git.session(remote).log(1)[1].hash
  vim.fn.writefile({ 'later' }, a .. '/later.txt'); assert(alice.stage('later.txt')); assert(alice.commit('Later commit'))
  local ok, _, result = alice.push_target(target)
  equal(ok, false, 'Selected publication cannot silently include a later commit')
  equal(result.target.ref, 'refs/heads/main', 'Refusal retains concrete destination')
  equal(git.session(remote).log(1)[1].hash, remote_before, 'Remote commit unchanged')
end)
test('optional nil async arguments preserve callbacks and release their reservation', function()
  local alice = git.session(a)
  local completed
  alice.fetch_async(nil, function(ok, output, result) completed = { ok, result } end)
  assert(vim.wait(1000, function() return completed end), 'Nil remote callback completes')
  equal(completed[1], true, 'Nil remote retains origin default')
  equal(completed[2].state.running, nil, 'Completion releases reservation')
  assert(alice.switch_create('after-nil'), 'Repository usable after default fetch')
end)
test('pull and ordinary push follow a differently named upstream without publishing the local name', function()
  local alice, bob = git.session(a), git.session(b)
  command(a, { 'push', 'origin', 'main:team-topic' })
  command(a, { 'switch', '-c', 'topic', '--track', 'origin/team-topic' })
  command(b, { 'fetch', 'origin' })
  command(b, { 'switch', '-c', 'team-topic', '--track', 'origin/team-topic' })
  vim.fn.writefile({ 'upstream change' }, b .. '/upstream.txt')
  assert(bob.stage('upstream.txt')); assert(bob.commit('Upstream update'))
  assert(bob.push('origin', 'team-topic'))
  local target = assert(alice.resolve_pull_target())
  equal(target.remote, 'origin', 'Pull remote follows upstream')
  equal(target.ref, 'refs/heads/team-topic', 'Pull names the source remote ref')
  assert(alice.pull_target(target, true))
  equal(alice.log(1)[1].message, 'Upstream update', 'Pulled intended branch')
  vim.fn.writefile({ 'local change' }, a .. '/local.txt')
  assert(alice.stage('local.txt')); assert(alice.commit('Local update'))
  target = assert(alice.resolve_push_target())
  equal(target.ref, 'refs/heads/team-topic', 'Push follows selected tracking destination')
  assert(alice.push_target(target))
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'No same-named remote topic created')
  assert(bob.pull('origin', 'team-topic'))
  equal(bob.log(1)[1].message, 'Local update', 'Published intended branch')
end)
test('implicit triangular push selects the local name and inspects the effective push URL', function()
  local alice = git.session(a)
  command(a, { 'push', 'origin', 'main:team-topic' })
  command(a, { 'switch', '-c', 'topic', '--track', 'origin/team-topic' })
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('fork', remote))
  command(a, { 'config', 'remote.fork.pushurl', fork })
  command(a, { 'config', 'remote.pushDefault', 'fork' })
  local target = assert(alice.resolve_push_target({ inspect_remote = true }))
  equal(target.ref, 'refs/heads/topic', 'Fork uses local name with implicit triangular policy')
  equal(target.requires_confirmation, true, 'Empty push URL requires first publication review')
  local ok = alice.push_target(target)
  equal(ok, false, 'Unconfirmed first publication refused at session seam')
  target.confirmed = true; assert(alice.push_target(target))
  equal(git.session(fork).has_local_branch('topic'), true, 'Published at push URL')
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'Fetch URL unchanged')
  equal(alice.branch_upstream('topic'), { remote = 'origin', branch = 'team-topic' }, 'Pull target retains different name')
end)
test('explicit current-branch push refspecs honor shorthand and suppress automatic tag publication', function()
  local alice = git.session(a)
  command(a, { 'config', 'push.default', 'matching' })
  command(a, { 'config', 'remote.origin.push', 'HEAD' })
  command(a, { 'config', 'push.followTags', 'true' })
  command(a, { 'tag', '-a', 'release', '-m', 'Release' })
  local target, err = alice.resolve_push_target()
  assert(target, err)
  equal(target.ref, 'refs/heads/main', 'HEAD shorthand maps to current branch')
  assert(alice.push_target(target))
  equal(command(remote, { 'tag', '--list' }), '', 'Ordinary branch publication does not add configured follow tags')
  command(a, { 'config', 'remote.origin.push', 'refs/heads/*:refs/heads/team-*' })
  target = assert(alice.resolve_push_target({ inspect_remote = true }))
  equal(target.ref, 'refs/heads/team-main', 'Single wildcard maps current source branch')
  equal(target.requires_confirmation, true, 'New mapped destination requires review')
  target.confirmed = true; assert(alice.push_target(target))
  equal(alice.remote_branch_exists('origin', 'team-main'), true, 'Published explicit configured destination')
end)
test('ordinary push entrypoints refuse forced refspecs and leave divergent remote history intact', function()
  local alice, bob = git.session(a), git.session(b)
  vim.fn.writefile({ 'bob history' }, b .. '/bob.txt')
  assert(bob.stage('bob.txt')); assert(bob.commit('Bob remote history')); assert(bob.push('origin', 'main'))
  vim.fn.writefile({ 'alice history' }, a .. '/alice.txt')
  assert(alice.stage('alice.txt')); assert(alice.commit('Alice divergent history'))
  local target = assert(alice.resolve_push_target())
  equal(alice.push_target(target), false, 'Resolved ordinary publication rejects remote divergence')
  equal(alice.push('origin', '+refs/heads/main:refs/heads/main'), false, 'Explicit ordinary publication refuses forcing')
  local callbacks = 0
  for _, method in ipairs({ alice.push_async, alice.push_set_upstream_async }) do
    method('origin', '+refs/heads/main:refs/heads/main', function(ok)
      equal(ok, false, 'Async ordinary publication refuses forcing'); callbacks = callbacks + 1
    end)
  end
  assert(vim.wait(5000, function() return callbacks == 2 end), 'Both async refusals complete')
  equal(git.session(remote).log(1)[1].message, 'Bob remote history', 'Teammate remote commit retained')
end)
test('ambiguous push policies and detached HEAD refuse synchronization with actionable results', function()
  local alice = git.session(a)
  local cases = {
    { 'push.default', { 'matching' } },
    { 'push.default', { 'nothing' } },
    { 'branch.main.merge', { 'refs/heads/main', 'refs/heads/other' } },
    { 'remote.origin.push', { 'refs/heads/main:refs/heads/one', 'refs/heads/main:refs/heads/two' } },
    { 'remote.origin.push', { '+refs/heads/main:refs/heads/main' } },
    { 'remote.origin.mirror', { 'true' } },
    { 'remote.origin.pushurl', { remote, root .. '/other.git' } },
  }
  for _, case in ipairs(cases) do
    command(a, { 'config', '--replace-all', case[1], case[2][1] })
    for index = 2, #case[2] do command(a, { 'config', '--add', case[1], case[2][index] }) end
    local target, reason = alice.resolve_push_target()
    equal(target, nil, 'Unsafe mapping has no destination: ' .. case[1])
    assert(reason and #reason > 0, 'Refusal explains configuration to repair')
    command(a, { 'config', '--unset-all', case[1] })
    if case[1] == 'branch.main.merge' then command(a, { 'config', case[1], 'refs/heads/main' }) end
  end
  command(a, { 'config', 'push.default', 'simple' })
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.remote', 'origin' })
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/main' })
  local target, reason = alice.resolve_push_target()
  equal(target, nil, 'Explicit simple policy refuses differently named upstream')
  assert(reason:find('simple', 1, true), 'Policy refusal explains simple')
  command(a, { 'config', '--unset', 'push.default' })
  local selected = assert(alice.resolve_push_target())
  assert(alice.checkout_detached('HEAD'))
  for _, resolve in ipairs({ alice.resolve_pull_target, alice.resolve_push_target }) do
    target, reason = resolve()
    equal(target, nil, 'Detached HEAD has no sync destination')
    assert(reason:find('detached HEAD', 1, true), 'Detached refusal is actionable')
  end
  equal(alice.push_target(selected), false, 'Delayed selection cannot publish after branch change')
  equal(git.session(remote).log(1)[1].message, 'Initial', 'Refusals preserve remote history')
end)
test('pull rebase keeps an unpublished local merge commit instead of flattening it', function()
  local alice, bob = git.session(a), git.session(b)
  vim.fn.writefile({ 'remote' }, b .. '/remote.txt'); assert(bob.stage('remote.txt')); assert(bob.commit('Remote work'))
  command(b, { 'push', 'origin', 'main' })
  assert(alice.switch_create('feature'))
  vim.fn.writefile({ 'feature' }, a .. '/feature.txt'); assert(alice.stage('feature.txt')); assert(alice.commit('Feature work'))
  assert(alice.switch('main'))
  command(a, { 'merge', '--no-ff', '-m', 'Merge feature', 'feature' })
  assert(alice.pull_target(assert(alice.resolve_pull_target()), true))
  equal(command(a, { 'log', '-1', '--format=%s' }), 'Merge feature', 'Local merge commit survives the pull')
  equal(#vim.split(command(a, { 'log', '-1', '--format=%P' }), ' '), 2, 'It is still a two-parent merge')
  equal(command(a, { 'rev-parse', 'HEAD^1' }), command(remote, { 'rev-parse', 'main' }), 'The merge was replayed on top of the remote history')
end)
test('pull uses full source refs for slash remote names and custom fetch mappings', function()
  local alice, bob = git.session(a), git.session(b)
  command(a, { 'push', 'origin', 'main:team-topic' })
  assert(alice.remote_add('team/upstream', remote))
  command(a, { 'config', 'remote.team/upstream.fetch', '+refs/heads/team-*:refs/remotes/custom/*' })
  assert(alice.fetch('team/upstream'))
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.remote', 'team/upstream' })
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/team-topic' })
  command(b, { 'fetch', 'origin' })
  command(b, { 'switch', '-c', 'team-topic', '--track', 'origin/team-topic' })
  vim.fn.writefile({ 'mapped upstream change' }, b .. '/mapped.txt')
  assert(bob.stage('mapped.txt')); assert(bob.commit('Mapped upstream update')); assert(bob.push('origin', 'team-topic'))
  local target = assert(alice.resolve_pull_target())
  equal(target.remote, 'team/upstream', 'Remote is never split at its slash')
  equal(target.ref, 'refs/heads/team-topic', 'Source ref is independent of tracking namespace')
  local done
  alice.pull_target_async(target, true, function(ok, output)
    assert(ok, table.concat(output, '\n')); done = true
  end)
  assert(vim.wait(5000, function() return done end), 'Async mapped pull completes')
  equal(alice.log(1)[1].message, 'Mapped upstream update', 'Fetched and rebased actual source branch')
  command(a, { 'config', 'remote.pushDefault', 'origin' })
  command(a, { 'config', 'branch.topic.pushRemote', 'team/upstream' })
  target = assert(alice.resolve_push_target())
  equal(target.remote, 'team/upstream', 'Branch pushRemote takes priority over repository push default')
  equal(target.ref, 'refs/heads/team-topic', 'Selected upstream destination remains full source branch')
end)
test('repository scalar push configuration overrides global values using Git precedence', function()
  local alice = git.session(a)
  local original_global = vim.env.GIT_CONFIG_GLOBAL
  local global = root .. '/global.gitconfig'
  vim.fn.writefile({ '[push]', ' default = matching', '[remote]', ' pushDefault = missing',
    '[branch "main"]', ' pushRemote = missing', '[remote "origin"]', ' mirror = true' }, global)
  vim.env.GIT_CONFIG_GLOBAL = global
  command(a, { 'config', 'push.default', 'current' })
  command(a, { 'config', 'remote.pushDefault', 'origin' })
  command(a, { 'config', 'branch.main.pushRemote', 'origin' })
  command(a, { 'config', 'remote.origin.mirror', 'false' })
  local target, err = alice.resolve_push_target()
  assert(target, err)
  equal(target.remote, 'origin', 'Local scalar destination overrides global configuration')
  equal(target.ref, 'refs/heads/main', 'Local push policy overrides global matching')
  assert(alice.push_target(target))
  vim.env.GIT_CONFIG_GLOBAL = original_global
end)
test('simple policy allows confirmed triangular first publication while refusing unconfigured central upstream', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'push.default', 'simple' })
  command(a, { 'config', 'remote.pushDefault', 'origin' })
  equal(alice.resolve_push_target(), nil, 'Central simple push still requires upstream')
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('fork', fork))
  command(a, { 'config', 'remote.pushDefault', 'fork' })
  local target, err = alice.resolve_push_target({ inspect_remote = true })
  assert(target, err)
  equal(target.ref, 'refs/heads/topic', 'Triangular simple publishes local branch name')
  equal(target.requires_confirmation, true, 'Triangular first publication requires review')
  equal(alice.push_target(target), false, 'Unconfirmed first publication changes no refs')
  target.confirmed = true; assert(alice.push_target(target))
  equal(git.session(fork).has_local_branch('topic'), true, 'Accepted first publication creates fork branch')
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'Central remote remains unchanged')
end)
test('configured branch destination shorthand publishes its full branch and refuses tag collisions', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.pushRemote', 'origin' })
  command(a, { 'config', 'remote.origin.push', 'topic:team-topic' })
  local target, err = alice.resolve_push_target({ inspect_remote = true })
  assert(target, err)
  equal(target.ref, 'refs/heads/team-topic', 'Unqualified branch destination expands to heads')
  target.confirmed = true; assert(alice.push_target(target))
  equal(alice.remote_branch_exists('origin', 'team-topic'), true, 'Published intended branch shorthand')
  command(a, { 'tag', 'team-topic' })
  assert(alice.push('origin', 'refs/tags/team-topic:refs/tags/team-topic'))
  target, err = alice.resolve_push_target()
  equal(target, nil, 'Shorthand refuses remote branch/tag destination collision')
  assert(err:find('ambiguous', 1, true), 'Collision explains ambiguous destination')
  command(a, { 'config', 'remote.origin.push', 'refs/heads/topic:refs/heads/team-topic' })
  target = assert(alice.resolve_push_target())
  assert(alice.push_target(target))
  command(a, { 'config', 'remote.origin.push', 'topic:tag-only' })
  assert(alice.push('origin', 'refs/tags/team-topic:refs/tags/tag-only'))
  target, err = alice.resolve_push_target()
  equal(target, nil, 'Existing tag-only shorthand cannot be treated as a branch')
  assert(err:find('branch', 1, true), 'Tag destination refusal explains branch scope')
end)
test('all ordinary push interfaces normalize mirror booleans consistently and refuse invalid policy', function()
  local alice = git.session(a)
  for _, value in ipairs({ 'FALSE', 'OFF', '0' }) do
    command(a, { 'config', 'remote.origin.mirror', value })
    local target, err = alice.resolve_push_target()
    assert(target, err)
    assert(alice.push_target(target))
    assert(alice.push('origin', 'main'))
  end
  for _, value in ipairs({ 'TRUE', 'not-a-boolean' }) do
    command(a, { 'config', 'remote.origin.mirror', value })
    local target, reason = alice.resolve_push_target()
    equal(target, nil, 'Unsafe mirror policy has no resolved target')
    local ok, output = alice.push('origin', 'main')
    equal(ok, false, 'Legacy ordinary push has the same mirror refusal')
    equal(output[1], reason, 'Mirror policy reports the same actionable result at both interfaces')
  end
end)
test('single-token source shorthand refuses colliding local branch and tag without changing remote refs', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.pushRemote', 'origin' })
  command(a, { 'config', 'remote.origin.push', 'topic' })
  command(a, { 'tag', 'topic' })
  local target, err = alice.resolve_push_target({ inspect_remote = true })
  equal(target, nil, 'Single-token branch/tag source collision refuses publication')
  assert(err:find('ambiguous', 1, true), 'Refusal explains source ambiguity')
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'No remote topic created')
  equal(git.session(remote).log(1)[1].message, 'Initial', 'Existing remote history remains')
end)
test('explicit local deletion of team/task leaves the team remote task untouched', function()
  local alice = git.session(a)
  assert(alice.remote_add('team', remote))
  assert(alice.push('team', 'main:task'))
  assert(alice.switch_create('team/task'))
  equal(alice.current_branch(), 'team/task', 'Current local branch keeps its full name despite colliding tracking ref')
  equal(alice.delete_local_branch('team/task', true), false, 'Force deletion refuses the current branch')
  equal(alice.has_local_branch('team/task'), true, 'Current branch remains')
  assert(alice.switch('main'))
  assert(alice.delete_local_branch('team/task', false))
  equal(alice.has_local_branch('team/task'), false, 'Local branch deleted')
  equal(alice.remote_branch_exists('team', 'task'), true, 'Remote task remains')
end)
test('local force deletion still refuses a branch checked out in another worktree', function()
  local alice = git.session(a)
  command(a, { 'worktree', 'add', '-b', 'linked-topic', root .. '/linked' })
  equal(alice.delete_local_branch('linked-topic', true), false, 'Force deletion respects linked worktree checkout')
  equal(alice.has_local_branch('linked-topic'), true, 'Linked worktree branch remains')
  equal(git.session(root .. '/linked').current_branch(), 'linked-topic', 'Linked worktree checkout remains')
end)
test('remote destinations retain slash remote names and full branches without guessing overlapping remotes', function()
  local alice = git.session(a)
  local added, add_details = alice.remote_add('team/upstream', remote)
  assert(added, table.concat(add_details, '\n'))
  local pushed, details = alice.push('team/upstream', 'main:feature/deep/task')
  assert(pushed, table.concat(details, '\n'))
  local target = { remote = 'team/upstream', branch = 'feature/deep/task' }
  local found = false
  for _, destination in ipairs(alice.remote_branch_destinations()) do
    if vim.deep_equal(destination, target) then found = true end
  end
  assert(found, 'Destination separates configured remote from full branch')
  -- New Git rejects this via remote add; existing/manual config can still overlap.
  command(a, { 'config', 'remote.team.url', remote })
  command(a, { 'config', 'remote.team.fetch', '+refs/heads/*:refs/remotes/team/*' })
  for _, destination in ipairs(alice.remote_branch_destinations()) do
    assert(destination.remote ~= 'team' and destination.remote ~= 'team/upstream', 'Ambiguous tracking ref is excluded')
  end
end)
test('remote deletion removes the full branch while preserving its local branch and same-named remote tag', function()
  local alice = git.session(a)
  assert(alice.switch_create('feature/deep/task'))
  assert(alice.switch('main'))
  command(a, { 'tag', 'feature/deep/task' })
  assert(alice.push('origin', 'refs/heads/feature/deep/task:refs/heads/feature/deep/task'))
  assert(alice.push('origin', 'refs/tags/feature/deep/task:refs/tags/feature/deep/task'))
  local deleted, details = alice.delete_remote_branch('origin', 'feature/deep/task')
  assert(deleted, table.concat(details, '\n'))
  equal(alice.remote_branch_exists('origin', 'feature/deep/task'), false, 'Remote branch removed')
  equal(alice.has_local_branch('feature/deep/task'), true, 'Local branch remains')
  local tag_ok, tag_output = alice.push('origin', 'refs/tags/feature/deep/task:refs/tags/feature/deep/task')
  assert(tag_ok and table.concat(tag_output, '\n'):find('Everything up%-to%-date'), 'Remote tag remains unchanged')
end)
test('independent sessions stage and commit in their captured repository after cwd changes', function()
  local alice, bob = git.session(a), git.session(b)
  vim.fn.writefile({ 'alice change' }, a .. '/alice.txt')
  vim.fn.writefile({ 'bob change' }, b .. '/bob.txt')
  vim.api.nvim_set_current_dir(b)
  assert(alice.stage('alice.txt'))
  assert(alice.commit('Alice session commit'))
  equal(alice.log(1)[1].message, 'Alice session commit', 'Alice session commit')
  equal(bob.log(1)[1].message, 'Initial', 'Bob history unchanged')
  equal(bob.parse_status()[1].file, 'bob.txt', 'Bob worktree stays unstaged')
end)
local function action(lhs)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
    if map.lhs == lhs then assert(map.callback, lhs .. ' callback missing'); map.callback(); return end
  end
  error('Missing mapping ' .. lhs)
end
local function reports(start, text)
  local count = 0
  for index = start + 1, #notifications do
    if notifications[index]:find(text, 1, true) then count = count + 1 end
  end
  return count
end
local function ui_text()
  local lines = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].buftype ~= 'prompt' then
      vim.list_extend(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end
  end
  return table.concat(lines, '\n')
end
test('Space checks out the cursor branch in Local Branches and keeps staging scoped to Worktree', function()
  local alice, bob = git.session(a), git.session(b)
  command(a, { 'branch', 'feature/deep/task' })
  vim.fn.writefile({ 'pending' }, a .. '/pending.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  ui.bottom_view_set('local_branches'); ui.focus('diff')
  local function select_branch(name)
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    for line, text in ipairs(lines) do
      if vim.trim(text:gsub('^%*', '')) == name then
        vim.api.nvim_win_set_cursor(0, { line, 0 }); return
      end
    end
    error('Missing branch row ' .. name)
  end
  select_branch('feature/deep/task')
  equal(alice.current_branch(), 'main', 'Moving the cursor only previews a branch')
  vim.api.nvim_set_current_dir(b)
  action(' ')
  equal(alice.current_branch(), 'feature/deep/task', 'Space checks out the exact cursor branch in the captured repository')
  equal(bob.current_branch(), 'main', 'Changed editor cwd does not redirect checkout')
  assert(ui_text():find('Branch: feature/deep/task', 1, true), 'Header refreshes after checkout')
  assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('* feature/deep/task', 1, true), 'Checked-out branch marker refreshes')
  action(' ')
  equal(alice.current_branch(), 'feature/deep/task', 'Space on the current branch is harmless')
  select_branch('main'); action(' ')
  equal(alice.current_branch(), 'main', 'Space can switch back')
  for _, view in ipairs({ 'remote_branches', 'diff_preview' }) do
    ui.bottom_view_set(view); action(' ')
    equal(alice.current_branch(), 'main', 'Space in ' .. view .. ' does not switch branches')
    equal(alice.diff({ '--cached', '--name-only' }), {}, 'Space in ' .. view .. ' does not stage a remembered file')
  end
  ui.focus('worktree'); action(' ')
  equal(alice.diff({ '--cached', '--name-only' }), { 'pending.txt' }, 'Space still stages the selected worktree file')
  action(' ')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Space still unstages the selected worktree file')
  ui.close()
end)
test('worktree files whose names Git quotes are listed and staged under their real names', function()
  local alice = git.session(a)
  local names = { 'citat"tecken.txt', 'med mellanslag.txt', 'rad\nbrytning.txt', 'åäö.txt' }
  for _, name in ipairs(names) do vim.fn.writefile({ 'new' }, a .. '/' .. name) end
  local listed = vim.tbl_map(function(entry) return entry.file end, alice.parse_status())
  table.sort(listed)
  equal(listed, names, 'Status names each file as it is on disk')
  assert(alice.stage(listed)); assert(alice.commit('Odd names'))
  command(a, { 'mv', 'file.txt', 'nytt -> namn.txt' })
  equal(alice.parse_status(), { { staged = 'R', unstaged = ' ', file = 'nytt -> namn.txt' } }, 'A rename is listed under its new name')
  assert(alice.commit('Rename'))
  vim.fn.writefile({ 'changed' }, a .. '/rad\nbrytning.txt')
  vim.fn.writefile({ 'changed' }, a .. '/åäö.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  assert(ui_text():find(' M åäö.txt', 1, true), 'Worktree shows the real name')
  ui.focus('worktree'); action(' ')
  equal(alice.parse_status()[1], { staged = 'M', unstaged = ' ', file = 'rad\nbrytning.txt' }, 'Space stages a file whose name holds a line break')
  vim.api.nvim_win_set_cursor(0, { 2, 0 }); action(' ')
  equal(alice.parse_status()[2], { staged = 'M', unstaged = ' ', file = 'åäö.txt' }, 'Space stages a file whose name holds non-ASCII letters')
  vim.api.nvim_win_set_cursor(0, { 2, 0 }); action(' ')
  equal(alice.parse_status()[2], { staged = ' ', unstaged = 'M', file = 'åäö.txt' }, 'Space unstages it again')
  ui.close()
end)
test('unstaging works before the first commit', function()
  local fresh = root .. '/fresh'
  command(root, { 'init', '--initial-branch=main', fresh })
  for _, name in ipairs({ 'one.txt', 'two.txt' }) do vim.fn.writefile({ name }, fresh .. '/' .. name) end
  local repo = git.session(fresh)
  assert(repo.stage({ 'one.txt', 'two.txt' }))
  vim.fn.writefile({ 'edited after staging' }, fresh .. '/one.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(fresh); plugin.open()
  ui.focus('worktree'); action(' ')
  equal(repo.diff({ '--cached', '--name-only' }), { 'two.txt' }, 'Space unstages the selected file')
  equal(vim.fn.readfile(fresh .. '/one.txt'), { 'edited after staging' }, 'Unstaging leaves the file itself alone')
  assert(repo.stage('one.txt')); plugin.refresh(); action('gsU')
  equal(repo.diff({ '--cached', '--name-only' }), {}, 'Unstage all empties the index')
  equal(#repo.parse_status(), 2, 'Both files remain as untracked work')
  ui.close()
end)
test('a detached HEAD is not listed as a local branch', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); assert(alice.switch('main'))
  assert(alice.checkout_detached('HEAD'))
  equal(alice.branches(), { 'main', 'topic' }, 'Only branches are listed')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, offered = vim.ui.select
  vim.ui.select = function(items, _, cb) offered = items; cb(nil) end
  action('gbs')
  equal(offered, { 'main', 'topic' }, 'Switch offers branches only')
  vim.ui.select = old_select; ui.close()
end)
test('Space checkout refuses to overwrite local changes and refreshes the actual branch', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'topic contents' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Topic'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'local edits' }, a .. '/file.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  ui.bottom_view_set('local_branches'); ui.focus('diff')
  for line, text in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if vim.trim(text) == 'topic' then vim.api.nvim_win_set_cursor(0, { line, 0 }); break end
  end
  local start = #notifications
  action(' ')
  equal(alice.current_branch(), 'main', 'Refused checkout leaves the current branch intact')
  equal(vim.fn.readfile(a .. '/file.txt'), { 'local edits' }, 'Refused checkout preserves local work')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Branch checkout never stages local edits')
  assert(ui_text():find('Branch: main', 1, true), 'Header shows the actual branch after failure')
  equal(reports(start, 'file.txt'), 1, 'Git checkout failure names the blocking file exactly once')
  ui.close()
end)
test('UI publication colors and descriptions use the snapshot and keep freshness visible after resizing', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'local' }, a .. '/local.txt'); assert(alice.stage('local.txt')); assert(alice.commit('Local only'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local function groups()
    local result = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == 'mylazygit-commits' then
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_get_namespaces().mylazygit, 0, -1, { details = true })) do result[mark[2] + 1] = mark[4].hl_group end
      end
    end
    return result
  end
  equal(groups()[1], 'MyLazyGitUnpushed', 'Local-only commit uses local color')
  equal(groups()[2], 'MyLazyGitPushed', 'Cached published commit uses published color')
  assert(ui_text():find('[local-only]', 1, true), 'Local-only description visible')
  assert(ui_text():find('Fetch: unobserved', 1, true), 'Unknown fetch freshness visible')
  assert(ui_text():find('live remote unverified', 1, true), 'Cached evidence is not live proof')
  assert(alice.fetch('origin')); plugin.refresh()
  assert(ui_text():find('Fetch: cached ', 1, true), 'Successful target fetch displays its time')
  command(a, { 'config', '--unset', 'branch.main.remote' }); plugin.refresh()
  equal(groups()[1], 'MyLazyGitUnknown', 'No upstream uses unknown color')
  equal(groups()[2], 'MyLazyGitUnknown', 'No upstream cannot mark prior commits published')
  assert(ui_text():find('[unknown]', 1, true), 'Unknown publication description visible')
  ui.focus('commits'); action('gct')
  for _, resize in ipairs({ false, true }) do
    local headers = 0
    if resize then vim.api.nvim_exec_autocmds('VimResized', {}) end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      if (lines[1] or ''):find('Branch:', 1, true) or (lines[1] or ''):find('Detached HEAD', 1, true) then
        headers = headers + 1
        local count = #lines
        while count > 0 and lines[count] == '' do count = count - 1 end
        assert(vim.api.nvim_win_get_height(win) >= count, 'All header descriptions fit at creation and resize')
      end
    end
    equal(headers, 1, 'Header geometry was inspected')
  end
  ui.close()
end)
test('rapid pull and push queues one push without inspecting the remote early', function()
  local alice = git.session(a)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_system, original_systemlist = vim.system, vim.fn.systemlist
  local complete, probes, pushes = nil, 0, 0
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'pull' then complete = callback; return {} end
    if cmd[4] == 'push' then pushes = pushes + 1 end
    return original_system(cmd, opts, callback)
  end
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'ls-remote' then probes = probes + 1 end
    return original_systemlist(cmd)
  end
  action('p'); assert(complete, 'Real pull entrypoint reached the async process boundary')
  local start = #notifications
  action('P'); action('P')
  local messages = vim.list_slice(notifications, start + 1)
  equal(probes, 0, 'Busy push must not contact the remote before the running operation finishes')
  equal(pushes, 0, 'Queued push waits for the pull')
  equal(#messages, 1, 'Repeated busy presses give one clear notification')
  assert(messages[1]:find('Queued [P]', 1, true), 'Notification names the queued action')
  complete({ code = 0, stdout = '', stderr = '' })
  assert(vim.wait(5000, function() return pushes > 0 and alice.running_mutation() == nil end), 'Queued push runs after the pull')
  vim.system, vim.fn.systemlist = original_system, original_systemlist
  ui.close()
  equal(pushes, 1, 'Repeated presses queue a single push')
  equal(probes, 0, 'Queued push still inspects the remote asynchronously')
end)
test('actions pressed during a running operation run in order afterwards while navigation stays immediate', function()
  local alice = git.session(a)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_system, complete = vim.system, nil
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'fetch' then complete = callback; return {} end
    return original_system(cmd, opts, callback)
  end
  action('f'); assert(complete, 'Fetch reached the async process boundary')
  vim.fn.writefile({ 'queued' }, a .. '/queued.txt')
  local view = ui.get_bottom_view()
  action('gsa'); action('gsU'); action(']')
  assert(ui.get_bottom_view() ~= view, 'Navigation is not queued')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Queued actions wait for the running operation')
  complete({ code = 0, stdout = '', stderr = '' })
  vim.system = original_system
  assert(vim.wait(5000, function() return alice.running_mutation() == nil and ui_text():find('Repository: ready', 1, true) end))
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Stage all then unstage all ran in the order pressed')
  equal(alice.status(), { '?? queued.txt' }, 'Both queued actions ran against the worktree')
  ui.close()
end)
test('queued actions are discarded when the UI closes before the running operation finishes', function()
  local alice = git.session(a)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_system, complete = vim.system, nil
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'fetch' then complete = callback; return {} end
    return original_system(cmd, opts, callback)
  end
  action('f'); assert(complete)
  vim.fn.writefile({ 'queued' }, a .. '/queued.txt')
  action('gsa'); ui.close()
  complete({ code = 0, stdout = '', stderr = '' })
  vim.system = original_system
  assert(vim.wait(5000, function() return alice.running_mutation() == nil end))
  plugin.open(); vim.wait(50)
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'A closed UI never runs stale actions')
  ui.close()
end)
test('ordinary push contacts the server once before publishing', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'publish' }, a .. '/publish.txt'); assert(alice.stage('publish.txt')); assert(alice.commit('Publish'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_system, probes = vim.system, 0
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'ls-remote' then probes = probes + 1 end
    return original_system(cmd, opts, callback)
  end
  action('P')
  assert(vim.wait(5000, function() return alice.running_mutation() == nil end))
  vim.system = original_system
  ui.close()
  equal(probes, 1, 'Publication reuses the destination check made under the same reservation')
  equal(command(remote, { 'rev-parse', 'main' }), command(a, { 'rev-parse', 'HEAD' }), 'Commit was published')
end)
test('UI reports a push the remote rejects exactly once', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'publish' }, a .. '/publish.txt'); assert(alice.stage('publish.txt')); assert(alice.commit('Publish'))
  local published = command(remote, { 'rev-parse', 'main' })
  vim.fn.writefile({ '#!/bin/sh', 'echo "refused by test hook" >&2', 'exit 1' }, remote .. '/hooks/pre-receive')
  vim.fn.setfperm(remote .. '/hooks/pre-receive', 'rwx------')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local start = #notifications
  action('P')
  assert(vim.wait(5000, function() return alice.running_mutation() == nil end), 'Rejected publication completes')
  ui.close()
  equal(reports(start, 'refused by test hook'), 1, 'Remote rejection is reported once')
  equal(reports(start, 'Pushed to'), 0, 'Rejected publication never claims success')
  equal(command(remote, { 'rev-parse', 'main' }), published, 'Rejected publication leaves the remote branch unchanged')
end)
test('UI reports a held publication and defers a second mutation until completion', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'publish' }, a .. '/publish.txt'); assert(alice.stage('publish.txt')); assert(alice.commit('Publish'))
  vim.fn.writefile({ '#!/bin/sh', 'touch "' .. root .. '/entered"', 'while test ! -e "' .. root .. '/release"; do sleep 0.01; done' }, remote .. '/hooks/pre-receive')
  vim.fn.setfperm(remote .. '/hooks/pre-receive', 'rwx------')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open(); action('P')
  assert(vim.wait(5000, function() return vim.fn.filereadable(root .. '/entered') == 1 and ui_text():find('Running: push_target_async', 1, true) end), 'Visible header reports publication still running')
  vim.fn.writefile({ 'pending' }, a .. '/pending.txt'); action('gsa')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'UI stage waits during publication')
  vim.fn.writefile({}, root .. '/release')
  assert(vim.wait(5000, function() return alice.repository_state().running == nil and ui_text():find('Repository: ready', 1, true) end), 'Completion refresh shows ready')
  equal(alice.diff({ '--cached', '--name-only' }), { 'pending.txt' }, 'Queued stage runs once publication completes')
  ui.close()
end)
test('push destination checks run asynchronously while reserving the repository', function()
  local alice = git.session(a)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_system, original_systemlist = vim.system, vim.fn.systemlist
  local pending, synchronous_probes, async_probes = nil, 0, 0
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'ls-remote' then synchronous_probes = synchronous_probes + 1 end
    return original_systemlist(cmd)
  end
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'ls-remote' then
      async_probes = async_probes + 1
      if not pending then pending = { cmd, opts, callback }; return {} end
    end
    return original_system(cmd, opts, callback)
  end
  action('P')
  local held = pending ~= nil and alice.repository_state().running ~= nil
  if pending then
    equal(alice.switch_create('during-inspection'), false, 'Other mutations are refused during preflight, before publication starts')
    original_system(unpack(pending))
  end
  assert(vim.wait(5000, function() return alice.repository_state().running == nil end))
  vim.system, vim.fn.systemlist = original_system, original_systemlist
  ui.close()
  equal(synchronous_probes, 0, 'Push must not block input with synchronous network inspection')
  assert(held, 'Push reserves the repository before waiting for remote inspection')
  assert(async_probes > 0, 'Destination inspection still runs before publication')
end)
for _, change in ipairs({ 'branch', 'head', 'endpoint', 'refspec' }) do
  test('async push inspection refuses changed ' .. change .. ' before publication', function()
    local alice = git.session(a)
    vim.fn.writefile({ 'publish' }, a .. '/publish.txt'); assert(alice.stage('publish.txt')); assert(alice.commit('Publish'))
    local target = assert(alice.resolve_push_target({ inspect_remote = true }))
    local remote_head = command(remote, { 'rev-parse', 'main' })
    local original, pending, completed, pushes = vim.system, nil, nil, 0
    vim.system = function(cmd, opts, callback)
      if cmd[4] == 'ls-remote' then pending = { cmd, opts, callback }; return {} end
      if cmd[4] == 'push' then pushes = pushes + 1 end
      return original(cmd, opts, callback)
    end
    alice.push_target_async(target, function(ok, output, result) completed = { ok, output, result } end)
    assert(pending, 'Revalidation waits at the remote process boundary')
    if change == 'branch' then command(a, { 'switch', '-c', 'elsewhere' })
    elseif change == 'head' then command(a, { '-c', 'user.name=Alice', '-c', 'user.email=alice@example.test', 'commit', '--allow-empty', '-m', 'External commit' })
    elseif change == 'endpoint' then command(a, { 'config', 'remote.origin.pushurl', b })
    else command(a, { 'config', 'remote.origin.push', 'main:refs/heads/elsewhere' }) end
    original(unpack(pending))
    assert(vim.wait(5000, function() return completed ~= nil end))
    vim.system = original
    equal(completed[1], false, 'Changed intent prevents publication')
    equal(pushes, 0, 'No push process starts after a changed selection')
    equal(command(remote, { 'rev-parse', 'main' }), remote_head, 'Remote history remains unchanged')
    equal(alice.repository_state().running, nil, 'Failed inspection releases its reservation')
    assert(alice.switch_create('after-refusal'), 'Further repository actions work')
  end)
end
test('async push inspection distinguishes missing remote branches and requires publication confirmation', function()
  local alice = git.session(a)
  command(remote, { 'update-ref', '-d', 'refs/heads/main' })
  local selected
  alice.resolve_push_target_async({ inspect_remote = true }, function(target, err) selected = { target, err } end)
  assert(vim.wait(5000, function() return selected ~= nil end))
  local target = assert(selected[1], selected[2])
  equal(target.remote_exists, false, 'Exit 2 means verified absence')
  equal(target.requires_confirmation, true, 'Deleted upstream requires review before recreation')
  local completed
  alice.push_target_async(target, function(ok, output) completed = { ok, output } end)
  assert(vim.wait(5000, function() return completed ~= nil end))
  equal(completed[1], false, 'Unconfirmed first publication is refused')
  assert(table.concat(completed[2], '\n'):find('Confirm', 1, true), 'Refusal explains confirmation')
  target.confirmed = true; completed = nil
  alice.push_target_async(target, function(ok) completed = { ok } end)
  assert(vim.wait(5000, function() return completed ~= nil end)); assert(completed[1])
  equal(command(remote, { 'rev-parse', 'main' }), target.head, 'Confirmed publication creates only the selected branch')
end)
test('async push inspection checks shorthand destination collisions without synchronous network calls', function()
  local alice = git.session(a)
  command(a, { 'config', 'remote.origin.push', 'main:team-topic' })
  command(remote, { 'tag', 'team-topic', 'main' })
  local original, selected = vim.fn.systemlist, nil
  vim.fn.systemlist = function(cmd)
    assert(not (type(cmd) == 'table' and cmd[4] == 'ls-remote'), 'Shorthand remote inspection must also be asynchronous')
    return original(cmd)
  end
  alice.resolve_push_target_async({ inspect_remote = true }, function(target, err) selected = { target, err } end)
  assert(vim.wait(5000, function() return selected ~= nil end))
  vim.fn.systemlist = original
  equal(selected[1], nil, 'Remote tag collision is refused')
  assert(selected[2]:find('non-branch', 1, true), 'Collision has an actionable diagnostic')
end)
test('async push inspection releases UI reservations when launching a probe fails', function()
  local alice = git.session(a)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original, start = vim.system, #notifications
  vim.system = function(cmd, opts, callback)
    if cmd[4] == 'ls-remote' then error('probe launch failed') end
    return original(cmd, opts, callback)
  end
  action('P')
  vim.system = original
  equal(alice.repository_state().running, nil, 'Failed preflight cannot leave the UI locked')
  assert(table.concat(vim.list_slice(notifications, start + 1), '\n'):find('probe launch failed', 1, true), 'Launch failure is reported')
  action('P')
  assert(vim.wait(5000, function() return alice.repository_state().running == nil end), 'Retry completes normally')
  ui.close()
end)
test('async push inspection preserves synchronous fallback and structured outcomes', function()
  local alice = git.session(a)
  local target = assert(alice.resolve_push_target({ inspect_remote = true }))
  local original, completed = vim.system, nil
  vim.system = nil
  alice.push_target_async(target, function(ok, output, result) completed = { ok, result } end)
  vim.system = original
  assert(completed[1], 'Fallback completes successfully')
  equal(completed[2].status, 'success', 'Process exit codes do not replace mutation outcome status')
  equal(alice.repository_state().running, nil, 'Fallback releases the reservation')
end)
for _, failure in ipairs({ 'review', 'publication' }) do
  test('async push inspection releases its reservation after ' .. failure .. ' exceptions', function()
    local alice = git.session(a)
    if failure == 'review' then command(remote, { 'update-ref', '-d', 'refs/heads/main' }) end
    local plugin, ui = require('mylazygit'), require('mylazygit.ui')
    vim.api.nvim_set_current_dir(a); plugin.open()
    local original_system, original_confirm = vim.system, vim.fn.confirm
    vim.fn.confirm = function() error('review provider failed') end
    vim.system = function(cmd, opts, callback)
      if cmd[4] == 'push' then error('publication launch failed') end
      return original_system(cmd, opts, callback)
    end
    action('P')
    local released = vim.wait(5000, function() return alice.repository_state().running == nil end)
    vim.system, vim.fn.confirm = original_system, original_confirm
    ui.close()
    assert(released, 'Asynchronous ' .. failure .. ' exception must release the reservation')
  end)
end
test('apply rebase recovery works through synchronous fallback without leaking editor environment', function()
  local alice = git.session(a)
  assert(alice.switch_create('feature'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Feature'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'main' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Main'))
  assert(alice.switch('feature'))
  local result = vim.system({ 'git', '-C', a, 'rebase', '--apply', 'main' }, { text = true }):wait()
  assert(result.code ~= 0, 'Real apply rebase conflicts')
  equal(alice.repository_state().operation, 'rebase', 'Apply directory detected')
  local original_system, original_editor = vim.system, vim.env.GIT_EDITOR
  vim.system = nil; vim.env.GIT_EDITOR = 'existing-editor'
  local completed
  alice.recover('rebase', 'abort', function(ok, _, outcome) completed = { ok, outcome } end)
  equal(completed[1], true, 'Abort allowed through old Neovim fallback')
  equal(completed[2].state.operation, nil, 'Abort clears apply rebase')
  equal(vim.env.GIT_EDITOR, 'existing-editor', 'Recovery restores editor environment')
  vim.system, vim.env.GIT_EDITOR = original_system, original_editor
end)
test('fork publication UI displays separate full targets and confirms the destination while preserving pull upstream', function()
  local alice = git.session(a)
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('my/fork', fork))
  command(a, { 'config', 'branch.main.pushRemote', 'my/fork' })
  command(a, { 'config', 'push.default', 'current' })
  vim.fn.writefile({ 'fork change' }, a .. '/fork.txt')
  assert(alice.stage('fork.txt')); assert(alice.commit('Fork publication'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup(); vim.api.nvim_set_current_dir(a); plugin.open()
  assert(ui_text():find('Pull: origin refs/heads/main', 1, true), 'Pull destination displayed separately')
  assert(ui_text():find('Push: my/fork refs/heads/main', 1, true), 'Push destination displayed separately')
  -- Header labels must be above every child pane, not obscured by their windows.
  local child_top = math.huge
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local cfg = vim.api.nvim_win_get_config(win)
    local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
    if ft == 'mylazygit-worktree' then child_top = cfg.row end
  end
  assert(child_top >= 5, 'Target header has reserved visible rows')
  local original_confirm, accepted, prompts = vim.fn.confirm, false, 0
  vim.fn.confirm = function(message, _, default)
    prompts = prompts + 1
    equal(message, 'Publish main to remote my/fork, branch refs/heads/main?', 'Full first publication destination')
    equal(default, 2, 'Publication defaults to cancellation')
    return accepted and 1 or 2
  end
  action('P')
  assert(vim.wait(5000, function() return prompts == 1 and alice.repository_state().running == nil end), 'Cancelled asynchronous review releases the repository')
  equal(alice.remote_branch_exists('my/fork', 'main'), false, 'Cancel leaves fork untouched')
  accepted = true; action('P')
  assert(vim.wait(5000, function() return alice.remote_branch_exists('my/fork', 'main') end), 'Confirmed fork publication completes')
  equal(alice.branch_upstream('main'), { remote = 'origin', branch = 'main' }, 'Pull upstream preserved')
  equal(prompts, 2, 'Both attempts reviewed full destination')
  vim.fn.confirm = original_confirm; ui.close()
end)
test('explicit push selection publishes the chosen destination unprompted and refuses cancellation and a stale branch', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_select, original_input, original_confirm = vim.ui.select, vim.ui.input, vim.fn.confirm
  local stage, prompts, pending = 'picker', 0
  vim.ui.select = function(items, opts, submit)
    equal(opts.prompt, 'Choose explicit push remote', 'Override identifies selection')
    assert(vim.tbl_contains(items, 'origin'), 'Configured remote offered')
    if stage == 'picker' then submit(nil) else submit('origin') end
  end
  vim.ui.input = function(_, submit)
    if stage == 'input' then submit(nil)
    elseif stage == 'stale' then pending = submit
    else submit('team/topic') end
  end
  -- A publish prompt would decline; choosing the remote and branch is the only confirmation.
  vim.fn.confirm = function() prompts = prompts + 1; return 2 end
  action('P')
  assert(notifications[#notifications]:find('gPp', 1, true), 'Missing mapping gives actionable selection')
  action('gPp'); stage = 'input'; action('gPp')
  equal(alice.running_mutation(), nil, 'Cancelled selections start no publication')
  equal(alice.remote_branch_exists('origin', 'team/topic'), false, 'Cancelled selections change no refs')
  stage = 'stale'; action('gPp'); assert(pending); assert(alice.switch('main')); pending('team/topic')
  equal(alice.running_mutation(), nil, 'Changed branch is refused before publication')
  equal(alice.remote_branch_exists('origin', 'team/topic'), false, 'Changed branch refusal changes no refs')
  assert(alice.switch('topic')); stage = 'chosen'; action('gPp')
  assert(vim.wait(5000, function() return alice.remote_branch_exists('origin', 'team/topic') end), 'Chosen first publication completes')
  equal(prompts, 0, 'Choosing the remote and branch is the confirmation; no publish prompt follows')
  equal(alice.branch_upstream('topic'), { remote = 'origin', branch = 'team/topic' }, 'First publication deliberately configures upstream')
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'Override does not publish fallback name')
  vim.ui.select, vim.ui.input, vim.fn.confirm = original_select, original_input, original_confirm; ui.close()
end)
test('stage commit pull workflow stops before publication when real upstream rebase conflicts', function()
  local alice, bob = git.session(a), git.session(b)
  vim.fn.writefile({ 'bob side' }, b .. '/file.txt')
  assert(bob.stage('file.txt')); assert(bob.commit('Bob upstream change')); assert(bob.push('origin', 'main'))
  vim.fn.writefile({ 'alice side' }, a .. '/file.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_callback, original_confirm, submit = vim.fn.prompt_setcallback, vim.fn.confirm
  vim.fn.prompt_setcallback = function(_, callback) submit = callback end
  vim.fn.confirm = function() error('Failed pull must stop before publication choice') end
  action('gsC'); assert(submit, 'Commit prompt opened'); submit('Alice conflicting change')
  assert(not vim.tbl_isempty(alice.diff({ '--name-only', '--diff-filter=U' })), 'Real upstream conflict remains for resolution')
  equal(git.session(remote).log(1)[1].message, 'Bob upstream change', 'Failed workflow preserves remote history')
  assert(ui_text():find('Recovery: rebase', 1, true), 'Partial failure refresh displays real recovery state')
  vim.fn.prompt_setcallback, vim.fn.confirm = original_callback, original_confirm; ui.close()
end)

test('commit pull push confirmation rejects reentrant UI mutations and releases on cancellation', function()
  local alice = git.session(a)
  -- Like P, the workflow asks only before first publication: publish main under a name the remote lacks.
  command(a, { 'config', 'remote.origin.push', 'refs/heads/main:refs/heads/review-main' })
  vim.fn.writefile({ 'chain' }, a .. '/chain.txt')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_callback, original_confirm, submit, reviewed = vim.fn.prompt_setcallback, vim.fn.confirm
  vim.fn.prompt_setcallback = function(_, cb) submit = cb end
  vim.fn.confirm = function(message)
    reviewed = message
    vim.fn.writefile({ 'independent action' }, a .. '/interleaved.txt')
    action('gsa')
    return 2
  end
  action('gsC'); assert(submit); submit('Chain commit')
  equal(reviewed, 'Publish main to remote origin, branch refs/heads/review-main?', 'First publication is reviewed before the workflow pushes')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Confirmation cannot lend ownership to another UI action')
  equal(alice.repository_state().running, nil, 'Cancellation releases compound reservation')
  equal(alice.log(1)[1].message, 'Chain commit', 'Completed commit remains after push cancellation')
  equal(alice.remote_branch_exists('origin', 'review-main'), false, 'Cancelled publication changes no refs')
  vim.fn.prompt_setcallback, vim.fn.confirm = original_callback, original_confirm
  ui.close()
end)
test('PR first publication uses its resolved differently named destination and cancellation preserves refs', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.pushRemote', 'origin' })
  command(a, { 'config', 'remote.origin.push', 'refs/heads/topic:refs/heads/review-topic' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original_confirm, accepted = vim.fn.confirm, false
  vim.fn.confirm = function(message, _, default)
    equal(message, 'Publish topic to remote origin, branch refs/heads/review-topic?', 'PR pre-push reviews resolved destination')
    equal(default, 2, 'PR first publication defaults to cancellation')
    return accepted and 1 or 2
  end
  action('gpr')
  equal(alice.remote_branch_exists('origin', 'review-topic'), false, 'Cancelled PR publication preserves remote')
  accepted = true; action('gpr')
  assert(vim.wait(5000, function() return ui_text():find('Title: topic', 1, true) end), 'PR form follows successful publication')
  equal(alice.remote_branch_exists('origin', 'review-topic'), true, 'PR publication uses configured branch')
  equal(alice.remote_branch_exists('origin', 'topic'), false, 'PR publication creates no fallback branch')
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'i')) do
    if map.lhs == '<Esc>' then map.callback(); break end
  end
  vim.fn.confirm = original_confirm; ui.close()
end)
test('fork PR creation qualifies the actual published head owner and explicit base repository', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.remote', 'origin' })
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/main' })
  command(a, { 'push', 'origin', 'main:topic' })
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('fork', 'git@github.com:fetch-owner/project.git'))
  command(a, { 'config', 'remote.fork.pushurl', 'git@github.com:contributor/project.git' })
  local ssh = root .. '/local-ssh'
  vim.fn.writefile({ '#!/bin/sh', 'for arg do', ' case "$arg" in',
    '  "git-upload-pack "*) exec git-upload-pack "' .. fork .. '" ;;',
    '  "git-receive-pack "*) exec git-receive-pack "' .. fork .. '" ;;',
    ' esac', 'done', 'exit 1' }, ssh)
  vim.fn.setfperm(ssh, 'rwx------')
  command(a, { 'config', 'core.sshCommand', ssh })
  command(a, { 'config', 'branch.topic.pushRemote', 'fork' })
  command(a, { 'push', 'fork', 'topic' })
  command(a, { 'remote', 'set-url', 'origin', 'https://github.com/upstream/project.git' })
  local bin, arguments = root .. '/bin', root .. '/gh-args'
  vim.fn.mkdir(bin, 'p')
  vim.fn.writefile({ '#!/bin/sh', 'printf "%s\\n" "$@" > "' .. arguments .. '"' }, bin .. '/gh')
  vim.fn.setfperm(bin .. '/gh', 'rwx------')
  local original_path, original_input = vim.env.PATH, vim.ui.input
  vim.env.PATH = bin .. ':' .. original_path
  local body_prompts = 0
  vim.ui.input = function(_, submit) body_prompts = body_prompts + 1; submit('') end
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open(); action('gpr')
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'i')) do if map.lhs == '<CR>' then map.callback(); break end end
  assert(vim.wait(5000, function() return vim.fn.filereadable(arguments) == 1 end), 'Local gh transport receives PR command')
  local args = vim.fn.readfile(arguments)
  local values = {}
  for index, arg in ipairs(args) do if arg:match('^%-%-') then values[arg] = args[index + 1] end end
  equal(values['--head'], 'contributor:topic', 'Fork PR head includes actual destination owner')
  equal(values['--repo'], 'upstream/project', 'PR targets explicit base repository')
  equal(alice.branch_upstream('topic'), { remote = 'origin', branch = 'main' }, 'PR creation preserves pull upstream')
  assert(vim.wait(5000, function() return alice.repository_state().running == nil end), 'First PR process completes before a second publication')
  vim.fn.delete(arguments)
  action('gpr')
  vim.api.nvim_buf_set_lines(0, 1, 2, false, { 'Base: topic' })
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'i')) do if map.lhs == '<CR>' then map.callback(); break end end
  equal(body_prompts, 2, 'Identical branch names across fork and base repositories are valid')
  assert(vim.wait(5000, function() return vim.fn.filereadable(arguments) == 1 end), 'Same-name fork PR reaches local gh transport')
  args = vim.fn.readfile(arguments)
  values = {}
  for index, arg in ipairs(args) do if arg:match('^%-%-') then values[arg] = args[index + 1] end end
  equal(values['--base'], 'topic', 'Base branch may share its name with fork head')
  equal(values['--head'], 'contributor:topic', 'Qualified fork identity remains intact')
  vim.env.PATH, vim.ui.input = original_path, original_input; ui.close()
end)
test('fork PR validates its base on the selected upstream remote when configured remote is the fork', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.remote', 'origin' })
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/main' })
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('fork', 'git@github.com:fetch-owner/project.git'))
  command(a, { 'config', 'remote.fork.pushurl', 'git@github.com:contributor/project.git' })
  local ssh = root .. '/local-ssh'
  vim.fn.writefile({ '#!/bin/sh', 'for arg do', ' case "$arg" in',
    '  "git-upload-pack "*) exec git-upload-pack "' .. fork .. '" ;;',
    '  "git-receive-pack "*) exec git-receive-pack "' .. fork .. '" ;;',
    ' esac', 'done', 'exit 1' }, ssh)
  vim.fn.setfperm(ssh, 'rwx------')
  command(a, { 'config', 'core.sshCommand', ssh })
  command(a, { 'config', 'branch.topic.pushRemote', 'fork' })
  command(a, { 'push', 'fork', 'topic' })
  command(a, { 'remote', 'set-url', 'origin', 'https://github.com/upstream/project.git' })
  local bin, arguments = root .. '/bin', root .. '/gh-args'
  vim.fn.mkdir(bin, 'p')
  vim.fn.writefile({ '#!/bin/sh', 'printf "%s\\n" "$@" > "' .. arguments .. '"' }, bin .. '/gh')
  vim.fn.setfperm(bin .. '/gh', 'rwx------')
  local original_path, original_input = vim.env.PATH, vim.ui.input
  vim.env.PATH = bin .. ':' .. original_path
  local body_prompted = false
  vim.ui.input = function(_, submit) body_prompted = true; submit('') end
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  command(a, { 'branch', '-d', 'main' })
  plugin.setup({ remote = 'fork' })
  vim.api.nvim_set_current_dir(a); plugin.open(); action('gpr')
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'i')) do if map.lhs == '<CR>' then map.callback(); break end end
  assert(body_prompted, 'Valid upstream main proceeds despite missing local/fork main')
  assert(vim.wait(5000, function() return vim.fn.filereadable(arguments) == 1 end), 'Local gh transport receives PR command')
  local args = vim.fn.readfile(arguments)
  local values = {}
  for index, arg in ipairs(args) do if arg:match('^%-%-') then values[arg] = args[index + 1] end end
  equal(values['--head'], 'contributor:topic', 'Fork PR head includes actual destination owner')
  equal(values['--repo'], 'upstream/project', 'PR targets explicit base repository')
  equal(alice.branch_upstream('topic'), { remote = 'origin', branch = 'main' }, 'PR creation preserves pull upstream')
  vim.env.PATH, vim.ui.input = original_path, original_input; ui.close(); plugin.setup({ remote = 'origin' })
end)
test('fork PR creation refuses unknown repository identities before publication or form entry', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  command(a, { 'config', 'branch.topic.remote', 'origin' })
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/main' })
  local fork = root .. '/fork.git'
  command(root, { 'init', '--bare', '--initial-branch=main', fork })
  assert(alice.remote_add('fork', fork))
  command(a, { 'config', 'branch.topic.pushRemote', 'fork' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  local original_confirm = vim.fn.confirm
  vim.fn.confirm = function() error('Unknown fork identity stops before publication choice') end
  vim.api.nvim_set_current_dir(a); plugin.open(); action('gpr')
  assert(notifications[#notifications]:find('GitHub repository identities', 1, true), 'Unknown identity explains needed GitHub URLs or explicit CLI choice')
  assert(not ui_text():find('Title: topic', 1, true), 'Unknown fork identity has no PR form')
  equal(alice.remote_branch_exists('fork', 'topic'), false, 'Unknown fork identity leaves remote untouched')
  equal(alice.branch_upstream('topic'), { remote = 'origin', branch = 'main' }, 'Unknown identity preserves existing upstream')
  vim.fn.confirm = original_confirm; ui.close()
end)
test('revisiting explicit push help retains one explanation heading', function()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local first
  for visit = 1, 2 do
    action('?')
    local help_buf = vim.api.nvim_get_current_buf()
    local selected
    for index, line in ipairs(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false)) do
      if line:find('[gPp]', 1, true) then selected = index end
    end
    assert(selected, 'Explicit destination action appears in help')
    vim.api.nvim_win_set_cursor(0, { selected, 0 })
    vim.api.nvim_exec_autocmds('CursorMoved', { buffer = help_buf })
    local explanation
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == 'mylazygit-explain' then explanation = vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
    end
    assert(explanation, 'Help explanation is visible')
    local headings = 0
    for _, line in ipairs(explanation) do if line == '[gPp] Choose explicit push destination' then headings = headings + 1 end end
    equal(headings, 1, 'Help does not accumulate titles on visit ' .. visit)
    if first then equal(explanation, first, 'Repeated help selection has stable content') else first = explanation end
    action('q')
  end
  ui.close()
end)
test('help search filters grouped keymaps and clearing it restores the full list', function()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open(); action('?')
  local help_buf, help_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local function buffer_of(filetype)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == filetype then return buf end
    end
  end
  local function keymap_lines()
    local found = {}
    for _, line in ipairs(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false)) do
      if line:match('^  %[') then table.insert(found, (vim.trim(line):gsub('%s+', ' '))) end
    end
    return found
  end
  local function search(text)
    local search_buf = buffer_of('mylazygit-help-search')
    vim.api.nvim_buf_set_lines(search_buf, 0, -1, false, { text })
    vim.api.nvim_exec_autocmds('TextChanged', { buffer = search_buf })
  end
  local all = keymap_lines()
  equal(vim.api.nvim_buf_get_lines(help_buf, 0, 1, false)[1], 'General', 'Keymaps are listed under group headings')
  equal(vim.api.nvim_win_get_cursor(help_win)[1], 2, 'Selection starts on the first keymap, not its heading')

  search('remote branch switch')
  equal(keymap_lines(), { '[gbR] Switch remote branch' }, 'All words must match across key, name and explanation')
  equal(vim.api.nvim_buf_get_lines(buffer_of('mylazygit-explain'), 0, 1, false)[1], '[gbR] Switch remote branch', 'The surviving match is selected and explained')
  search('gpf')
  assert(vim.tbl_contains(keymap_lines(), '[gPF] Rewrite with reviewed lease'), 'Lowercase search ignores case')
  equal(vim.api.nvim_buf_get_lines(buffer_of('mylazygit-explain'), 0, 1, false)[1], '[gPF] Rewrite with reviewed lease', 'A key match is selected ahead of explanations that mention it')
  search('GPF')
  equal(keymap_lines(), {}, 'Uppercase search is case-sensitive')
  search('no-such-keymap')
  equal(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), { 'No keymaps match "no-such-keymap"' }, 'An empty result says so')

  action('<Esc>')
  equal(keymap_lines(), all, 'Esc clears an active search before closing')
  action('<Esc>')
  equal(buffer_of('mylazygit-help'), nil, 'Esc with an empty search closes help')
  equal(buffer_of('mylazygit-help-search'), nil, 'The search field closes with help')
  ui.close()
end)
test('dedicated remote deletion confirms the exact destination and cancellation changes no refs', function()
  local alice = git.session(a)
  assert(alice.remote_add('team/upstream', remote))
  assert(alice.push('team/upstream', 'main:feature/deep/task'))
  assert(alice.switch_create('feature/deep/task'))
  assert(alice.switch('main'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup()
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  local original_select, original_confirm = vim.ui.select, vim.fn.confirm
  local cancel_picker, confirmation, confirmations = true, 2, 0
  vim.ui.select = function(items, opts, submit)
    equal(opts.prompt, 'Delete remote branch (Esc to finish)', 'Dedicated action picker')
    local target
    for _, destination in ipairs(items) do
      if type(destination) == 'table' and destination.remote == 'team/upstream' and destination.branch == 'feature/deep/task' then
        target = destination
      end
    end
    if not target then submit(nil); return end
    equal(opts.format_item(target), 'remote: team/upstream | branch: feature/deep/task', 'Picker disambiguates destination')
    if cancel_picker then submit(nil) else submit(target) end
  end
  vim.fn.confirm = function(message, _, default)
    confirmations = confirmations + 1
    equal(message, 'Delete remote branch feature/deep/task on remote team/upstream?', 'Exact destination confirmation')
    equal(default, 2, 'Confirmation defaults to cancellation')
    return confirmation
  end
  action('gbx')
  equal(confirmations, 0, 'Picker cancellation does not confirm')
  equal(alice.remote_branch_exists('team/upstream', 'feature/deep/task'), true, 'Picker cancellation leaves remote ref')
  cancel_picker = false
  action('gbx')
  equal(alice.remote_branch_exists('team/upstream', 'feature/deep/task'), true, 'Confirmation cancellation leaves remote ref')
  equal(alice.has_local_branch('feature/deep/task'), true, 'Cancellation leaves local ref')
  confirmation = 1
  action('gbx')
  equal(alice.remote_branch_exists('team/upstream', 'feature/deep/task'), false, 'Confirmed remote destination deleted')
  equal(alice.has_local_branch('feature/deep/task'), true, 'Remote action leaves local ref')
  vim.ui.select, vim.fn.confirm = original_select, original_confirm
  ui.close()
end)
test('local UI deletion keeps safety checks and identifies force deletion separately', function()
  local alice = git.session(a)
  assert(alice.remote_add('team', remote))
  assert(alice.push('team', 'main:task'))
  assert(alice.switch_create('team/task'))
  vim.fn.writefile({ 'unique commit' }, a .. '/topic.txt')
  assert(alice.stage('topic.txt'))
  assert(alice.commit('Unmerged topic'))
  assert(alice.switch('main'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  local original_select, original_confirm = vim.ui.select, vim.fn.confirm
  local force, confirmation, confirmations = false, 2, 0
  vim.ui.select = function(items, opts, submit)
    equal(opts.prompt, (force and 'Force delete local branch (-D)' or 'Delete local branch (-d)') .. ' (Esc to finish)', 'Local deletion scope is explicit')
    assert(not vim.tbl_contains(items, 'main'), 'Current branch is excluded from deletion picker')
    assert(vim.tbl_contains(items, 'team/task'), 'Slash-named local branch is selectable')
    submit('team/task')
  end
  vim.fn.confirm = function(message, _, default)
    confirmations = confirmations + 1
    equal(message, 'Force delete local branch team/task?', 'Only force deletion asks, and says so')
    equal(default, 2, 'Local confirmation defaults to cancellation')
    return confirmation
  end
  action('gbd')
  equal(confirmations, 0, 'Safe deletion asks nothing')
  equal(alice.has_local_branch('team/task'), true, 'Safe deletion refuses unmerged branch')
  force = true
  action('gbD')
  equal(alice.has_local_branch('team/task'), true, 'Force cancellation preserves local branch')
  confirmation = 1
  action('gbD')
  equal(alice.has_local_branch('team/task'), false, 'Explicit force deletion removes unmerged local branch')
  equal(alice.remote_branch_exists('team', 'task'), true, 'Local deletion never touches remote task')
  vim.ui.select, vim.fn.confirm = original_select, original_confirm
  ui.close()
end)
test('bulk local UI deletion runs unprompted and reports partial failure without forcing', function()
  local alice = git.session(a)
  command(a, { 'branch', 'merged-one' }); command(a, { 'branch', 'merged-two' })
  assert(alice.switch_create('unmerged'))
  vim.fn.writefile({ 'unique' }, a .. '/unique'); assert(alice.stage('unique')); assert(alice.commit('Unique'))
  assert(alice.switch('main'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, old_confirm = vim.ui.select, vim.fn.confirm
  local choices, choice_index, confirmations = { 'merged-one', 'unmerged', 'merged-two' }, 0, 0
  vim.ui.select = function(items, opts, cb)
    assert(opts.prompt:find('Esc to finish', 1, true), 'Picker explains how to finish selecting')
    assert(not vim.tbl_contains(items, 'main'), 'Current branch is never selectable')
    choice_index = choice_index + 1
    assert(vim.tbl_contains(items, choices[choice_index]), 'Only remaining branches are selectable')
    for index = 1, choice_index - 1 do assert(not vim.tbl_contains(items, choices[index]), 'Selected branch is not offered again') end
    cb(choices[choice_index])
  end
  vim.fn.confirm = function() confirmations = confirmations + 1; return 2 end
  action('gbd')
  equal(confirmations, 0, 'Safe delete asks nothing: Git refuses unmerged branches')
  assert(not alice.has_local_branch('merged-one') and not alice.has_local_branch('merged-two'), 'Merged branches deleted despite one refusal')
  assert(alice.has_local_branch('unmerged'), 'Safe bulk delete preserves unmerged history')
  local message = notifications[#notifications]
  assert(message:find('Deleted: merged-one', 1, true) and message:find('Deleted: merged-two', 1, true) and message:find('Failed: unmerged', 1, true), 'Summary distinguishes successful and failed branches')
  vim.ui.select, vim.fn.confirm = old_select, old_confirm; ui.close()
end)
test('bulk remote UI deletion lists exact destinations and preserves local branches and tags', function()
  local alice = git.session(a)
  assert(alice.remote_add('team/upstream', remote))
  for _, branch in ipairs({ 'feature/deep/one', 'feature/deep/two' }) do
    command(a, { 'branch', branch }); command(a, { 'tag', branch })
    assert(alice.push('team/upstream', 'refs/heads/' .. branch .. ':refs/heads/' .. branch))
    assert(alice.push('team/upstream', 'refs/tags/' .. branch .. ':refs/tags/' .. branch))
  end
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, old_confirm = vim.ui.select, vim.fn.confirm
  local picked, confirmation, confirmations, cancel_picker = {}, 2, 0, true
  vim.ui.select = function(items, opts, cb)
    if cancel_picker then cb(nil); return end
    for _, target in ipairs(items) do
      if target.remote == 'team/upstream' and target.branch:find('feature/deep/', 1, true) then
        assert(not picked[target.branch], 'Selected remote destination is removed')
        equal(opts.format_item(target), 'remote: team/upstream | branch: ' .. target.branch, 'Remote and full branch shown separately')
        picked[target.branch] = true; cb(target); return
      end
    end
    cb(nil)
  end
  vim.fn.confirm = function(message, _, default)
    confirmations = confirmations + 1
    equal(default, 2, 'Remote batch confirmation defaults to cancellation')
    for _, branch in ipairs({ 'feature/deep/one', 'feature/deep/two' }) do
      assert(message:find('remote: team/upstream | branch: ' .. branch, 1, true), 'Confirmation lists exact destination')
    end
    return confirmation
  end
  action('gbx'); equal(confirmations, 0, 'Empty selection cancels without confirmation')
  cancel_picker = false; action('gbx')
  assert(alice.remote_branch_exists('team/upstream', 'feature/deep/one') and alice.remote_branch_exists('team/upstream', 'feature/deep/two'), 'Cancelled confirmation preserves entire batch')
  picked, confirmation = {}, 1; action('gbx')
  equal(confirmations, 2, 'Each batch uses one confirmation')
  for _, branch in ipairs({ 'feature/deep/one', 'feature/deep/two' }) do
    assert(not alice.remote_branch_exists('team/upstream', branch), 'Selected remote branch deleted')
    assert(alice.has_local_branch(branch), 'Local branch remains')
    equal(command(remote, { 'rev-parse', 'refs/tags/' .. branch }), command(a, { 'rev-parse', 'main' }), 'Same-named remote tag remains')
  end
  assert(alice.remote_branch_exists('origin', 'main'), 'Unselected remote branch remains')
  assert(notifications[#notifications]:find('Deleted: remote: team/upstream | branch: feature/deep/one', 1, true), 'Summary identifies destination')
  vim.ui.select, vim.fn.confirm = old_select, old_confirm; ui.close()
end)
test('bulk remote UI deletion reports a rejected branch and still deletes other selected destinations', function()
  local alice = git.session(a)
  assert(alice.push('origin', 'main:kept')); assert(alice.push('origin', 'main:removed'))
  local hook = remote .. '/hooks/pre-receive'
  vim.fn.writefile({ '#!/bin/sh', 'while read old new ref; do', '  if test "$ref" = refs/heads/kept; then echo "kept is protected" >&2; exit 1; fi', 'done' }, hook)
  vim.fn.setfperm(hook, 'rwxr-xr-x')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, old_confirm = vim.ui.select, vim.fn.confirm
  local choices, index = { 'kept', 'removed' }, 0
  vim.ui.select = function(items, _, cb)
    index = index + 1
    for _, target in ipairs(items) do if target.branch == choices[index] then cb(target); return end end
    cb(nil)
  end
  vim.fn.confirm = function() return 1 end
  action('gbx')
  assert(alice.remote_branch_exists('origin', 'kept'), 'Rejected destination remains intact')
  assert(not alice.remote_branch_exists('origin', 'removed'), 'Other selected destination still deleted')
  assert(alice.remote_branch_exists('origin', 'main'), 'Unselected destination remains intact')
  local message = notifications[#notifications]
  assert(message:find('Failed: remote: origin | branch: kept', 1, true) and message:find('Deleted: remote: origin | branch: removed', 1, true), 'Partial outcome identifies both destinations')
  assert(message:find('kept is protected', 1, true), 'Server diagnostic included')
  vim.ui.select, vim.fn.confirm = old_select, old_confirm; ui.close()
end)
test('bulk force UI deletion protects worktree branches and cancels stale selections', function()
  local alice = git.session(a)
  assert(alice.switch_create('unique-one'))
  vim.fn.writefile({ 'unique' }, a .. '/unique'); assert(alice.stage('unique')); assert(alice.commit('Unique'))
  command(a, { 'branch', 'unique-two' }); assert(alice.switch('main'))
  command(a, { 'worktree', 'add', '-b', 'linked-topic', root .. '/linked-topic' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, old_confirm = vim.ui.select, vim.fn.confirm
  local choices, index, confirmations, confirmation = { 'unique-one', 'linked-topic', 'unique-two' }, 0, 0, 2
  vim.ui.select = function(items, opts, cb)
    assert(opts.prompt:find('Force delete', 1, true), 'Force picker remains explicit')
    index = index + 1; cb(choices[index])
  end
  vim.fn.confirm = function(message, _, default)
    confirmations = confirmations + 1
    assert(message:find('Force delete 3 local branches?', 1, true), 'Force applies to whole confirmed list')
    equal(default, 2, 'Force confirmation defaults to cancellation')
    return confirmation
  end
  action('gbD')
  for _, branch in ipairs(choices) do assert(alice.has_local_branch(branch), 'Force cancellation preserves every branch') end
  index, confirmation = 0, 1; action('gbD')
  assert(not alice.has_local_branch('unique-one') and not alice.has_local_branch('unique-two'), 'Confirmed force deletes unmerged branches')
  assert(alice.has_local_branch('linked-topic'), 'Linked worktree branch remains protected')
  assert(notifications[#notifications]:find('Failed: linked-topic', 1, true), 'Protected branch refusal reported')
  command(a, { 'branch', 'stale-one' }); command(a, { 'branch', 'stale-two' })
  local pending
  vim.ui.select = function(items, _, cb)
    if vim.tbl_contains(items, 'stale-one') then cb('stale-one') else pending = cb end
  end
  vim.fn.confirm = function() error('Stale multi-selection must not reach confirmation') end
  action('gbd'); assert(pending, 'Second selection can be delayed')
  command(a, { 'branch', 'external-change' }); pending(nil)
  assert(alice.has_local_branch('stale-one') and alice.has_local_branch('stale-two'), 'Ref change preserves selected branches')
  vim.ui.select, vim.fn.confirm = old_select, old_confirm; ui.close()
end)
test('remote deletion omits unsupported fetch mappings instead of guessing a remote branch', function()
  local alice = git.session(a)
  assert(alice.push('origin', 'main:topic'))
  assert(alice.push('origin', 'main:release/topic'))
  command(a, { 'update-ref', '-d', 'refs/remotes/origin/topic' })
  command(a, { 'config', 'remote.origin.fetch', '+refs/heads/release/*:refs/remotes/origin/*' })
  assert(alice.fetch('origin'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  local original_select, original_confirm = vim.ui.select, vim.fn.confirm
  vim.ui.select = function() error('Unsupported mapping must not offer a guessed destination') end
  vim.fn.confirm = function() error('Unsupported mapping must not offer a deletion confirmation') end
  local mappings = {
    { '+refs/heads/release/*:refs/remotes/origin/*' },
    { '+refs/heads/*:refs/remotes/origin/*', '+refs/heads/release/*:refs/remotes/origin/*' },
    { '+refs/heads/topic:refs/remotes/origin/topic', '+refs/heads/release/topic:refs/remotes/origin/topic' },
  }
  for _, specs in ipairs(mappings) do
    command(a, { 'config', '--unset-all', 'remote.origin.fetch' })
    for _, spec in ipairs(specs) do command(a, { 'config', '--add', 'remote.origin.fetch', spec }) end
    equal(alice.remote_branch_destinations(), {}, 'Custom or additional fetch mappings have no deletion destination')
    action('gbx')
    assert(notifications[#notifications]:find('standard fetch mappings', 1, true), 'Empty picker explains unsupported mappings')
    equal(alice.remote_branch_exists('origin', 'topic'), true, 'Unrelated topic remains')
    equal(alice.remote_branch_exists('origin', 'release/topic'), true, 'Actual mapped release/topic remains')
  end
  -- A custom mapping may write another configured remote's tracking namespace.
  assert(alice.remote_add('team', remote))
  command(a, { 'config', '--unset-all', 'remote.origin.fetch' })
  command(a, { 'config', 'remote.origin.fetch', '+refs/heads/release/*:refs/remotes/team/*' })
  assert(alice.fetch('origin'))
  equal(alice.remote_branch_destinations(), {}, 'Cross-remote namespace mapping has no guessed destination')
  action('gbx')
  equal(alice.remote_branch_exists('team', 'topic'), true, 'Unrelated branch on canonical remote remains')
  equal(alice.remote_branch_exists('origin', 'release/topic'), true, 'Cross-mapped source branch remains')
  vim.ui.select, vim.fn.confirm = original_select, original_confirm
  ui.close()
end)
test('delayed UI commit remains in its original repository after close and reopen', function()
  local plugin = require('mylazygit')
  local ui = require('mylazygit.ui')
  plugin.setup()
  vim.api.nvim_set_current_dir(a)
  vim.fn.writefile({ 'prompt change' }, a .. '/prompt.txt')
  plugin.open()
  action('gsa')
  local original = vim.fn.prompt_setcallback
  local submit
  vim.fn.prompt_setcallback = function(_, cb) submit = cb end
  action('c')
  vim.fn.prompt_setcallback = original
  assert(submit, 'commit prompt was shown')
  ui.close()
  vim.api.nvim_set_current_dir(b)
  plugin.open()
  local before = ui_text()
  submit('Delayed Alice commit')
  equal(git.session(a).log(1)[1].message, 'Delayed Alice commit', 'Delayed commit belongs to Alice')
  equal(git.session(b).log(1)[1].message, 'Initial', 'Bob history unchanged')
  equal(ui_text(), before, 'Old completion must not redraw Bob UI')
  ui.close()
end)
test('delayed UI commit refuses changed history and leaves the current index visible', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'pending' }, a .. '/pending.txt'); assert(alice.stage('pending.txt'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local original, submit = vim.fn.prompt_setcallback
  vim.fn.prompt_setcallback = function(_, cb) submit = cb end
  action('c'); vim.fn.prompt_setcallback = original
  command(a, { 'commit', '-m', 'External commit' })
  vim.fn.writefile({ 'new work' }, a .. '/new.txt'); assert(alice.stage('new.txt'))
  submit('Stale commit')
  equal(alice.log(1)[1].message, 'External commit', 'Old prompt cannot commit changed repository')
  equal(alice.diff({ '--cached', '--name-only' }), { 'new.txt' }, 'New staged work preserved')
  ui.close()
end)
local function published_topic(alice)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'draft' }, a .. '/topic.txt'); assert(alice.stage('topic.txt')); assert(alice.commit('Draft topic'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local reviewed = command(remote, { 'rev-parse', 'refs/heads/topic' })
  vim.fn.writefile({ 'rewritten' }, a .. '/topic.txt'); assert(alice.stage('topic.txt')); command(a, { 'commit', '--amend', '-m', 'Rewritten topic' })
  return reviewed
end
local function teammate_push(bob)
  command(b, { 'fetch', 'origin' }); command(b, { 'switch', 'topic' })
  vim.fn.writefile({ 'teammate' }, b .. '/teammate.txt'); assert(bob.stage('teammate.txt')); assert(bob.commit('Teammate work'))
  assert(bob.push('origin', 'topic'))
  return command(b, { 'rev-parse', 'HEAD' })
end
test('reviewed rewrite publishes only after confirming the full destination and reviewed remote commit', function()
  local alice = git.session(a)
  local reviewed = published_topic(alice)
  local target, err = alice.resolve_rewrite_target()
  assert(target, err)
  equal({ target.remote, target.ref, target.expected }, { 'origin', 'refs/heads/topic', reviewed }, 'Review identifies full destination and remote commit')
  local ok, output = alice.push_rewrite_target(target)
  equal(ok, false, 'Unreviewed rewrite refused')
  assert(table.concat(output, '\n'):find('Review', 1, true), 'Refusal asks for review')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), reviewed, 'Unreviewed rewrite changes no remote ref')
  target.confirmed = true
  assert(alice.push_rewrite_target(target))
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), command(a, { 'rev-parse', 'HEAD' }), 'Reviewed rewrite published')
end)
test('rewrite without remote history is refused before review', function()
  local alice = git.session(a)
  assert(alice.switch_create('unpublished'))
  command(a, { 'config', 'remote.pushDefault', 'origin' }); command(a, { 'config', 'push.default', 'current' })
  local target, reason = alice.resolve_rewrite_target()
  equal(target, nil, 'Unpublished destination has nothing to rewrite')
  assert(reason:find('No remote history at origin refs/heads/unpublished', 1, true), 'Refusal names the missing destination')
end)
test('teammate advance after review rejects the rewrite even after a fetch and keeps the teammate commit', function()
  local alice, bob = git.session(a), git.session(b)
  local reviewed = published_topic(alice)
  local target = assert(alice.resolve_rewrite_target())
  target.confirmed = true
  local teammate = teammate_push(bob)
  assert(alice.fetch('origin'))
  equal(command(a, { 'rev-parse', 'refs/remotes/origin/topic' }), teammate, 'Fetch observed the teammate advance')
  local completed
  alice.push_rewrite_target_async(target, function(ok, output, outcome) completed = { ok, output, outcome } end)
  assert(vim.wait(5000, function() return completed end), 'Async rewrite completes')
  equal(completed[1], false, 'Stale reviewed lease rejected')
  equal(completed[3].status, 'failed', 'Rejection reported as failed publication')
  equal(target.expected, reviewed, 'Reviewed expectation is not renewed')
  equal(alice.push_rewrite_target(target), false, 'Retrying the same review stays rejected')
  equal(alice.push_target(alice.resolve_push_target()), false, 'Ordinary publication does not overwrite the teammate either')
  command(remote, { 'merge-base', '--is-ancestor', teammate, 'refs/heads/topic' })
end)
test('rewrite is rejected when the reviewed remote branch was deleted', function()
  local alice = git.session(a)
  published_topic(alice)
  local target = assert(alice.resolve_rewrite_target())
  target.confirmed = true
  command(b, { 'push', 'origin', '--delete', 'topic' })
  equal(alice.push_rewrite_target(target), false, 'Lease on a deleted branch rejected')
  equal(vim.system({ 'git', '-C', remote, 'show-ref', '--verify', '--quiet', 'refs/heads/topic' }):wait().code, 1, 'Deleted branch is not recreated by the rewrite')
end)
test('rewrite is rejected when the reviewed remote branch was deleted and recreated', function()
  local alice, bob = git.session(a), git.session(b)
  published_topic(alice)
  local target = assert(alice.resolve_rewrite_target())
  target.confirmed = true
  command(b, { 'push', 'origin', '--delete', 'topic' })
  command(b, { 'switch', '-c', 'topic' })
  vim.fn.writefile({ 'recreated' }, b .. '/recreated.txt'); assert(bob.stage('recreated.txt')); assert(bob.commit('Recreated topic'))
  command(b, { 'push', 'origin', 'topic' })
  local recreated = command(b, { 'rev-parse', 'HEAD' })
  equal(alice.push_rewrite_target(target), false, 'Lease on a recreated branch rejected')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), recreated, 'Recreated branch unchanged')
end)
test('main is protected from rewriting during review by default', function()
  local alice = git.session(a)
  command(a, { 'commit', '--amend', '-m', 'Rewritten initial' })
  local target, reason = alice.resolve_rewrite_target()
  equal(target, nil, 'Main is protected by default')
  assert(reason:find('Protected branch refs/heads/main', 1, true), 'Refusal names the protected destination')
end)
test('an empty protected list cannot unprotect main during review', function()
  local alice = git.session(a)
  command(a, { 'commit', '--amend', '-m', 'Rewritten initial' })
  local target, reason = alice.resolve_rewrite_target({ protected = {} })
  equal(target, nil, 'Main stays protected with an empty list')
  assert(reason:find('Protected branch refs/heads/main', 1, true), 'Refusal names main')
end)
test('execution refuses main even when the target protection list was emptied', function()
  local alice = git.session(a)
  local main_before = command(remote, { 'rev-parse', 'refs/heads/main' })
  command(a, { 'commit', '--amend', '-m', 'Rewritten initial' })
  local forged = assert(alice.resolve_push_target({ inspect_remote = true }))
  forged.expected, forged.confirmed, forged.protected = main_before, true, {}
  local ok, output = alice.push_rewrite_target(forged)
  equal(ok, false, 'Execution refuses main despite the emptied protection list')
  assert(table.concat(output, '\n'):find('Protected branch refs/heads/main', 1, true), 'Refusal names main')
  equal(command(remote, { 'rev-parse', 'refs/heads/main' }), main_before, 'Protected remote history unchanged')
end)
test('additional protected branches are refused during review', function()
  local alice = git.session(a)
  published_topic(alice)
  local target, reason = alice.resolve_rewrite_target({ protected = { 'refs/heads/topic' } })
  equal(target, nil, 'Additional configured branch is protected')
  assert(reason:find('Protected branch refs/heads/topic', 1, true), 'Refusal names destination')
end)
local function open_rewrite_ui(opts, respond)
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup(opts); vim.api.nvim_set_current_dir(a); plugin.open()
  local original_confirm = vim.fn.confirm
  vim.fn.confirm = respond
  return function()
    vim.fn.confirm = original_confirm; ui.close()
    plugin.setup({ merge_workflow = { main_branch = 'main' }, protected_branches = {} })
  end
end
test('rewrite UI review shows destination, endpoint and both commits and cancels by default', function()
  local alice = git.session(a)
  local reviewed = published_topic(alice)
  local review
  local close = open_rewrite_ui({}, function(message, choices, default) review = { message, choices, default }; return 2 end)
  action('gPF')
  equal(review, { 'Rewrite remote origin (' .. remote .. '), branch refs/heads/topic?\nReviewed remote commit: ' .. reviewed
    .. '\nLocal topic commit ' .. command(a, { 'rev-parse', 'HEAD' }) .. ' replaces it only while the remote still has that commit.',
    '&Rewrite\n&Cancel', 2 }, 'Review shows endpoint, destination and both commits, defaulting to cancel')
  equal(notifications[#notifications], 'Rewrite cancelled', 'Cancellation reported')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), reviewed, 'Cancellation changes no remote ref')
  close()
end)
test('rewrite UI publishes the reviewed rewrite after confirmation', function()
  local alice = git.session(a)
  published_topic(alice)
  local close = open_rewrite_ui({}, function() return 1 end)
  action('gPF')
  assert(vim.wait(5000, function() return command(remote, { 'rev-parse', 'refs/heads/topic' }) == command(a, { 'rev-parse', 'HEAD' }) end), 'Reviewed rewrite completes')
  close()
end)
test('rewrite UI refuses configured main before review', function()
  local alice = git.session(a)
  published_topic(alice)
  local prompts = 0
  local close = open_rewrite_ui({ merge_workflow = { main_branch = 'topic' } }, function() prompts = prompts + 1; return 1 end)
  action('gPF')
  assert(notifications[#notifications]:find('Protected branch refs/heads/topic', 1, true), 'Configured main is protected')
  equal(prompts, 0, 'Refused before review')
  close()
end)
test('rewrite UI refuses configured protected branches before review', function()
  local alice = git.session(a)
  published_topic(alice)
  local prompts = 0
  local close = open_rewrite_ui({ protected_branches = { 'topic' } }, function() prompts = prompts + 1; return 1 end)
  action('gPF')
  assert(notifications[#notifications]:find('Protected branch refs/heads/topic', 1, true), 'Additional configured branch is protected')
  equal(prompts, 0, 'Refused before review')
  close()
end)
test('rewrite UI reports a lease rejected by Git', function()
  local alice, bob = git.session(a), git.session(b)
  published_topic(alice)
  local teammate
  local close = open_rewrite_ui({}, function() teammate = teammate_push(bob); return 1 end)
  action('gPF')
  assert(vim.wait(5000, function() return notifications[#notifications]:find('Rewrite rejected; the remote kept its history. Fetch and review again.', 1, true) end), 'Lease rejection advises fetch and review')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), teammate, 'Teammate commit kept')
  close()
end)
test('rewrite UI reports a pre-push refusal with its own reason', function()
  local alice = git.session(a)
  local reviewed = published_topic(alice)
  local close = open_rewrite_ui({}, function() command(a, { 'switch', 'main' }); return 1 end)
  local count = #notifications
  action('gPF')
  assert(vim.wait(5000, function() return #notifications > count and notifications[#notifications]:find('changed since target selection', 1, true) end), 'Refusal reason shown')
  equal(reports(count, 'changed since target selection'), 1, 'Refusal reason is announced once')
  for i = count + 1, #notifications do
    assert(not notifications[i]:find('Rewrite rejected', 1, true), 'Pre-push refusal does not claim a lease rejection')
  end
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), reviewed, 'Refusal changes no remote ref')
  close()
end)
test('rewrite help names the reviewed-lease action', function()
  local close = open_rewrite_ui({}, function() return 2 end)
  action('?')
  assert(ui_text():find('Rewrite with reviewed lease', 1, true), 'Help names the rewrite action')
  action('q')
  close()
end)
test('AI commit and cancellation prompts retain the invocation repository', function()
  local ai = require('mylazygit.ai')
  ai.setup({ api_key = 'test-placeholder' })
  local original_system, original_input = vim.fn.system, vim.ui.input
  vim.fn.system = function(cmd)
    if type(cmd) == 'table' and cmd[1] == 'curl' then
      return vim.json.encode({ choices = { { message = { content = 'suggested message' } } } })
    end
    return original_system(cmd)
  end
  local submit
  vim.ui.input = function(_, cb) submit = cb end
  vim.fn.writefile({ 'AI change' }, a .. '/ai.txt')
  assert(git.session(a).stage('ai.txt'))
  vim.api.nvim_set_current_dir(a)
  ai.generate_commit_message()
  assert(submit, 'AI confirmation shown')
  vim.api.nvim_set_current_dir(b)
  submit('Alice AI commit')
  equal(git.session(a).log(1)[1].message, 'Alice AI commit', 'AI commit stays in Alice')
  equal(git.session(b).log(1)[1].message, 'Initial', 'Bob unchanged by AI confirmation')
  vim.fn.writefile({ 'cancel change' }, a .. '/ai.txt')
  assert(git.session(a).stage('ai.txt'))
  vim.api.nvim_set_current_dir(a)
  ai.generate_commit_message()
  vim.api.nvim_set_current_dir(b)
  submit(nil)
  equal(git.session(a).parse_status()[1].staged, ' ', 'AI cancellation unstages Alice')
  vim.fn.system, vim.ui.input = original_system, original_input
end)
test('AI commit sends a staged diff larger than one command-line argument and shortens overlong lines', function()
  local alice, ai = git.session(a), require('mylazygit.ai')
  local bin, original_path, original_input = root .. '/bin', vim.env.PATH, vim.ui.input
  vim.fn.mkdir(bin, 'p')
  -- Stands in for curl: keeps the request body it is given on stdin and answers like OpenRouter.
  vim.fn.writefile({ '#!/bin/sh', 'cat > "' .. root .. '/request.json"',
    [[printf '%s' '{"choices":[{"message":{"content":"describe large change"}}]}']] }, bin .. '/curl')
  vim.fn.setfperm(bin .. '/curl', 'rwx------')
  vim.env.PATH = bin .. ':' .. original_path
  ai.setup({ api_key = 'test-placeholder' })
  local lines = {}
  for index = 1, 300 do lines[index] = string.rep('y', 900) end
  lines[#lines + 1] = string.rep('x', 200000)
  vim.fn.writefile(lines, a .. '/large.txt'); assert(alice.stage('large.txt'))
  local suggestion
  vim.ui.input = function(opts, submit) suggestion = opts.default; submit(opts.default) end
  ai.generate_commit_message(alice)
  vim.env.PATH, vim.ui.input = original_path, original_input
  equal(suggestion, 'describe large change', 'Model suggestion reaches the confirmation prompt')
  equal(alice.log(1)[1].message, 'describe large change', 'Large staged change is committed with the suggestion')
  local body = table.concat(vim.fn.readfile(root .. '/request.json'), '\n')
  assert(#body > 131072, 'Request exceeds the size of a single command-line argument')
  local prompt = vim.json.decode(body).messages[2].content
  assert(prompt:find('+' .. string.rep('y', 900) .. '\n', 1, true), 'Lines within the limit are sent whole')
  assert(prompt:find('+' .. string.rep('x', 999) .. ' ... truncated 199001 bytes ...', 1, true), 'Overlong line keeps its start and says what was dropped')
  assert(not prompt:find(string.rep('x', 1000), 1, true), 'Overlong line is not sent whole')
end)
test('AI confirmation refuses changed staged content and cancellation preserves another action’s index', function()
  local alice, ai = git.session(a), require('mylazygit.ai')
  ai.setup({ api_key = 'test-placeholder' })
  local original_system, original_input = vim.fn.system, vim.ui.input
  vim.fn.system = function(cmd)
    if type(cmd) == 'table' and cmd[1] == 'curl' then return vim.json.encode({ choices = { { message = { content = 'suggested' } } } }) end
    return original_system(cmd)
  end
  local submit
  vim.ui.input = function(_, cb) submit = cb end
  vim.fn.writefile({ 'old' }, a .. '/ai.txt'); assert(alice.stage('ai.txt'))
  ai.generate_commit_message(alice)
  vim.fn.writefile({ 'changed' }, a .. '/ai.txt'); assert(alice.stage('ai.txt'))
  submit('Stale AI message')
  equal(alice.log(1)[1].message, 'Initial', 'AI cannot commit a changed index')
  submit(nil)
  equal(alice.diff({ '--cached', '--name-only' }), { 'ai.txt' }, 'Stale cancellation cannot unstage changed work')
  vim.fn.system, vim.ui.input = original_system, original_input
end)
test('a stale conflict recovery confirmation cannot commit a replacement merge', function()
  local alice = git.session(a)
  for _, branch in ipairs({ 'feature1', 'feature2' }) do
    assert(alice.switch_create(branch))
    vim.fn.writefile({ branch }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit(branch))
    assert(alice.switch('main'))
  end
  vim.fn.writefile({ 'main' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Main'))
  assert(not alice.merge('feature1'))
  local resolver = require('mylazygit.conflict')
  local original_select, pending = vim.ui.select
  vim.ui.select = function(_, _, cb) pending = cb end
  resolver.open('file.txt', alice); action('a'); action('s')
  assert(vim.wait(5000, function() return pending end), 'First merge commit confirmation opened')
  local original_head = alice.repository_state().head
  command(a, { 'merge', '--abort' })
  assert(not alice.merge('feature2'))
  vim.fn.writefile({ 'main' }, a .. '/file.txt'); command(a, { 'add', 'file.txt' })
  pending('Commit')
  assert(vim.wait(1000, function() return alice.repository_state().running == nil end))
  equal(alice.repository_state().operation, 'merge', 'Replacement merge remains available for its own review')
  equal(alice.repository_state().head, original_head, 'Old confirmation cannot commit a different merge')
  vim.ui.select = original_select; resolver.close()
end)
local function resolver_conflict(style, operation, sides)
  local alice = git.session(a)
  command(a, { 'config', 'merge.conflictStyle', style })
  assert(alice.switch_create('topic'))
  local files = sides and sides.files or { 'file.txt' }
  for _, file in ipairs(files) do vim.fn.writefile(sides and sides.theirs or { 'topic side' }, a .. '/' .. file) end
  assert(alice.stage(files)); assert(alice.commit('Replay topic'))
  assert(alice.switch('main'))
  for _, file in ipairs(files) do vim.fn.writefile(sides and sides.ours or { 'main side' }, a .. '/' .. file) end
  assert(alice.stage(files)); assert(alice.commit('Main'))
  if operation == 'rebase' then
    assert(alice.switch('topic'))
    local result = vim.system({ 'git', '-C', a, 'rebase', 'main' }, { text = true }):wait()
    assert(result.code ~= 0, 'Real rebase conflict created')
  else
    assert(not alice.merge('topic'), 'Real merge conflict created')
  end
  return alice
end
local function save_resolver_and_stop()
  local original_select, stopped = vim.ui.select, false
  vim.ui.select = function(_, _, cb) stopped = true; cb('Stop here') end
  action('s')
  local completed = vim.wait(5000, function() return stopped end)
  vim.ui.select = original_select
  assert(completed, 'Saving opens the explicit stop/continue prompt')
end
local function file_bytes(path)
  return table.concat(vim.fn.readfile(path, 'b'), '\n')
end
local function put_bytes(path, bytes)
  assert(vim.fn.writefile(vim.split(bytes, '\n', { plain = true }), path, 'b') == 0)
end
test('conflict resolver preserves exact LF CRLF BOM and final newline bytes when saving a side', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local cases = {
    { source = '\239\187\191<<<<<<< HEAD\nmain side\n=======\ntopic side\n>>>>>>> topic\n', expected = '\239\187\191main side\n' },
    { source = 'prefix\n<<<<<<< HEAD\nmain side\n||||||| base\ninitial\n=======\ntopic side\n>>>>>>> topic\nsuffix\n', expected = 'prefix\nmain side\nsuffix\n' },
    { source = 'prefix\r\n<<<<<<< HEAD\r\nmain side\r\n||||||| base\r\ninitial\r\n=======\r\ntopic side\r\n>>>>>>> topic\r\nsuffix\r\n', expected = 'prefix\r\nmain side\r\nsuffix\r\n' },
    { source = '\239\187\191prefix\n<<<<<<< HEAD\nmain side\n=======\ntopic side\n>>>>>>> topic\nsuffix', expected = '\239\187\191prefix\nmain side\nsuffix' },
    { source = 'prefix\r\n<<<<<<< HEAD\r\nmain side\r\n=======\r\ntopic side\r\n>>>>>>> topic', expected = 'prefix\r\nmain side' },
    { source = 'prefix\n<<<<<<< HEAD\nmain side\n=======\ntopic side\n>>>>>>> topic\nsuffix\r', expected = 'prefix\nmain side\nsuffix\r' },
  }
  for _, case in ipairs(cases) do
    put_bytes(a .. '/file.txt', case.source)
    resolver.open('file.txt', alice); action('l'); save_resolver_and_stop()
    equal(file_bytes(a .. '/file.txt'), case.expected, 'Saved file preserves its original formatting')
    local staged = vim.system({ 'git', '-C', a, 'show', ':file.txt' }):wait()
    equal(staged.stdout, case.expected, 'Index contains exactly the chosen formatted result')
  end
  resolver.close()
end)
test('conflict resolver rejects stale content and formatting changes without overwriting or staging', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local original = file_bytes(a .. '/file.txt')
  local unmerged = command(a, { 'ls-files', '--unmerged' })
  for _, changed in ipairs({ original .. 'external edit\n', original:sub(1, -2), (original:gsub('\n', '\r\n')) }) do
    put_bytes(a .. '/file.txt', original)
    resolver.open('file.txt', alice); action('a')
    put_bytes(a .. '/file.txt', changed)
    local before = #notifications
    action('s')
    equal(file_bytes(a .. '/file.txt'), changed, 'Edits made after loading survive save attempt')
    equal(command(a, { 'ls-files', '--unmerged' }), unmerged, 'Stale choice never enters the index')
    assert(table.concat(notifications, '\n', before + 1):find('changed since opening', 1, true), 'Stale file diagnostic explains reopening')
    resolver.close()
  end
end)
test('conflict resolver refuses saving unresolved choices even when a confirmation provider accepts', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local original, unmerged = file_bytes(a .. '/file.txt'), command(a, { 'ls-files', '--unmerged' })
  resolver.open('file.txt', alice)
  local old_confirm, old_select = vim.fn.confirm, vim.ui.select
  vim.fn.confirm = function() return 1 end
  local prompt
  vim.ui.select = function(_, _, cb) prompt = true; cb('Stop here') end
  local before = #notifications
  action('s'); vim.wait(100, function() return prompt end)
  vim.fn.confirm, vim.ui.select = old_confirm, old_select
  equal(file_bytes(a .. '/file.txt'), original, 'Unresolved content is not rewritten')
  equal(command(a, { 'ls-files', '--unmerged' }), unmerged, 'Unresolved markers remain unmerged')
  assert(not prompt, 'Incomplete resolution cannot offer operation completion')
  assert(table.concat(notifications, '\n', before + 1):find('unresolved', 1, true), 'Save diagnostic asks for complete choices')
  resolver.close()
end)
test('conflict resolver keeps a saved choice retryable after real staging failure', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local unmerged = command(a, { 'ls-files', '--unmerged' })
  resolver.open('file.txt', alice); action('l')
  put_bytes(a .. '/.git/index.lock', '')
  local before = #notifications
  action('s')
  equal(file_bytes(a .. '/file.txt'), 'main side\n', 'Chosen file is saved before Git tries staging')
  equal(command(a, { 'ls-files', '--unmerged' }), unmerged, 'Failed stage keeps real unmerged entries')
  assert(not table.concat(notifications, '\n', before + 1):find('Saved and staged', 1, true), 'Failed stage never announces resolution')
  vim.fn.delete(a .. '/.git/index.lock')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':file.txt' }), 'main side', 'Retry stages the saved choice')
  equal(alice.repository_state().conflicts, {}, 'Successful retry clears conflict state')
  resolver.close()
end)
test('conflict resolver rejects failed writes without staging or offering completion', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local original, unmerged = file_bytes(a .. '/file.txt'), command(a, { 'ls-files', '--unmerged' })
  for _, failure in ipairs({ function() return -1 end, function() error('disk unavailable') end }) do
    resolver.open('file.txt', alice); action('a')
    local old_write, old_select = vim.fn.writefile, vim.ui.select
    local prompt
    vim.fn.writefile = failure
    vim.ui.select = function() prompt = true end
    local before = #notifications
    action('s'); vim.wait(100, function() return prompt end)
    vim.fn.writefile, vim.ui.select = old_write, old_select
    equal(file_bytes(a .. '/file.txt'), original, 'Failed writer leaves fixture content intact')
    equal(command(a, { 'ls-files', '--unmerged' }), unmerged, 'Write failure never stages markers')
    assert(not prompt, 'Failed write cannot offer completion')
    assert(not table.concat(notifications, '\n', before + 1):find('Saved and staged', 1, true), 'Failed write never reports resolution')
    resolver.close()
  end
end)
test('conflict resolver reports remaining files and refreshes UI before offering merge completion', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'initial' }, a .. '/other.txt'); assert(alice.stage('other.txt')); assert(alice.commit('Second file'))
  alice = resolver_conflict('diff3', 'merge', { files = { 'file.txt', 'other.txt' } })
  local plugin, ui, resolver = require('mylazygit'), require('mylazygit.ui'), require('mylazygit.conflict')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, prompts, submit = vim.ui.select, {}
  vim.ui.select = function(items, opts, cb) prompts[#prompts + 1] = { items = items, prompt = opts.prompt }; submit = cb end
  resolver.open('file.txt', alice); action('l'); action('s')
  assert(vim.wait(5000, function() return #prompts == 1 end))
  equal(alice.repository_state().conflicts, { 'other.txt' }, 'Session reports exactly the remaining unmerged file')
  equal(prompts[1].items, { 'Stop here', 'other.txt' }, 'Remaining picker offers the unresolved file')
  assert(prompts[1].prompt:find('1 remaining', 1, true), 'Picker reports the exact remaining count')
  assert(ui_text():find('UU other.txt', 1, true), 'Underlying UI refresh keeps remaining file unmerged')
  assert(not ui_text():find('UU file.txt', 1, true), 'Underlying UI refresh removes the saved file conflict')
  submit('other.txt'); action('h'); action('s')
  assert(vim.wait(5000, function() return #prompts == 2 end))
  equal(alice.repository_state().conflicts, {}, 'Both saved choices clear actual index conflicts')
  equal(prompts[2].items, { 'Commit', 'Stop here' }, 'Completion offered only once all unmerged entries disappear')
  submit('Stop here'); vim.ui.select = old_select
  equal(command(a, { 'show', ':file.txt' }), 'main side', 'First file keeps its chosen side')
  equal(command(a, { 'show', ':other.txt' }), 'topic side', 'Second file keeps its independent side')
  resolver.close(); ui.close()
end)
test('conflict resolver never offers completion when remaining unmerged inspection fails', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  resolver.open('file.txt', alice); action('a')
  local old_system, old_select = vim.fn.systemlist, vim.ui.select
  vim.fn.systemlist = function(cmd)
    if type(cmd) == 'table' and cmd[4] == 'diff' and cmd[5] == '--name-only' and cmd[6] == '--diff-filter=U' then
      old_system({ 'git', '-C', a, 'invalid-inspection-command' }); return {}
    end
    return old_system(cmd)
  end
  local prompt
  vim.ui.select = function() prompt = true end
  local before = #notifications
  action('s'); vim.wait(200, function() return prompt end)
  vim.fn.systemlist, vim.ui.select = old_system, old_select
  assert(not prompt, 'Unknown index state cannot offer merge completion')
  assert(table.concat(notifications, '\n', before + 1):find('inspect', 1, true), 'Inspection failure has a diagnostic')
  equal(alice.repository_state().operation, 'merge', 'Inspection failure never continues the operation')
  resolver.close()
end)
test('conflict resolution session rejects unresolved or malformed output before writing and staging', function()
  local alice = resolver_conflict('diff3', 'merge')
  local original, unmerged = file_bytes(a .. '/file.txt'), command(a, { 'ls-files', '--unmerged' })
  local candidates = { original, original:gsub('>>>>>>>[^\n]*\n', ''), (original:gsub('|||||||', '||||||')) }
  for _, content in ipairs(candidates) do
    local ok, _, result = alice.resolve_conflict('file.txt', content, { contents = original })
    equal(ok, false, 'Public session refuses incomplete marker output')
    equal(result.status, 'failed', 'Invalid output cannot be reported as successful resolution')
    equal(file_bytes(a .. '/file.txt'), original, 'Invalid output is never written')
    equal(command(a, { 'ls-files', '--unmerged' }), unmerged, 'Invalid output never replaces index conflict stages')
  end
end)
test('conflict resolver stages the selected literal filename without staging matching unrelated files', function()
  local alice = git.session(a)
  local file = 'star*.txt'
  put_bytes(a .. '/' .. file, 'initial\n'); command(a, { '--literal-pathspecs', 'add', '--', file }); assert(alice.commit('Literal file'))
  assert(alice.switch_create('topic'))
  put_bytes(a .. '/' .. file, 'topic side\n'); command(a, { '--literal-pathspecs', 'add', '--', file }); assert(alice.commit('Topic literal'))
  assert(alice.switch('main'))
  put_bytes(a .. '/' .. file, 'main side\n'); command(a, { '--literal-pathspecs', 'add', '--', file }); assert(alice.commit('Main literal'))
  assert(not alice.merge('topic'))
  put_bytes(a .. '/star-other.txt', 'unrelated\n')
  local resolver = require('mylazygit.conflict')
  resolver.open(file, alice); action('l'); save_resolver_and_stop()
  equal(command(a, { 'diff', '--cached', '--name-only' }), '', 'Chosen ours equals HEAD and unrelated file is not staged')
  equal(command(a, { 'ls-files', '--others', '--exclude-standard' }), 'star-other.txt', 'Unrelated matching filename stays untracked')
  resolver.close()
end)
test('conflict resolver diff3 ours choice excludes ancestor and stages the chosen side', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local original = vim.fn.readfile(a .. '/file.txt')
  original[#original + 1] = ''
  resolver.open('file.txt', alice)
  equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), original, 'Unresolved preview preserves Git markers and ancestor')
  action('l')
  equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'main side', '' }, 'Choosing ours excludes ancestor markers and contents')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':file.txt' }), 'main side', 'Index contains only ours')
  equal(alice.repository_state().conflicts, {}, 'Saved side removes the unmerged session entry')
  equal(alice.repository_state().operation, 'merge', 'Resolution leaves operation available for recovery')
  resolver.close()
end)
test('conflict resolver rebase names the rebased base and replayed commit with Git marker labels', function()
  local alice = resolver_conflict('diff3', 'rebase')
  local resolver = require('mylazygit.conflict')
  resolver.open('file.txt', alice)
  local titles = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    for _, part in ipairs(vim.api.nvim_win_get_config(win).title or {}) do titles[#titles + 1] = part[1] end
  end
  local title_text = table.concat(titles, '\n')
  assert(title_text:find('Rebased base (ours): HEAD', 1, true), 'Ours means rebased base during rebase')
  assert(title_text:find('Replayed commit (theirs):', 1, true) and title_text:find('(Replay topic)', 1, true), 'Theirs names actual replayed marker commit')
  assert(ui_text():find('Operation: rebase', 1, true), 'Active operation is visible')
  action('h')
  equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'topic side', '' }, 'Theirs selects the replayed commit without ancestor')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':file.txt' }), 'topic side', 'Index holds replayed choice')
  equal(alice.repository_state().conflicts, {}, 'Session shows resolved rebase file')
  equal(alice.repository_state().operation, 'rebase', 'Choosing a side does not continue rebase')
  resolver.close()
end)
test('conflict resolver lists and resolves an unmerged file whose name Git quotes', function()
  local alice = resolver_conflict('merge', 'merge', { files = { 'åäö fil.txt' } })
  local resolver = require('mylazygit.conflict')
  equal(resolver.get_conflicted_files(alice), { 'åäö fil.txt' }, 'Unmerged file is named as it is on disk')
  resolver.open(resolver.get_conflicted_files(alice)[1], alice); action('l')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':åäö fil.txt' }), 'main side', 'Chosen side is staged under the real name')
  equal(alice.repository_state().conflicts, {}, 'File is resolved')
  resolver.close()
end)
test('conflict resolver keeps marker-like lines outside the conflict as ordinary content', function()
  local alice = resolver_conflict('merge', 'merge')
  local resolver = require('mylazygit.conflict')
  local above, below = { 'Title', '=====', '>>> print(1)', '<<< here', '|||', 'Summary', '=======' }, { '==========', '>>>>>>>>>> quoted', '=======' }
  local function around(middle) return vim.list_extend(vim.list_extend(vim.deepcopy(above), middle), below) end
  vim.fn.writefile(around(vim.fn.readfile(a .. '/file.txt')), a .. '/file.txt')
  resolver.open('file.txt', alice); action('l')
  save_resolver_and_stop()
  equal(vim.split(command(a, { 'show', ':file.txt' }), '\n'), around({ 'main side' }), 'Lines around the conflict are staged unchanged')
  equal(alice.repository_state().conflicts, {}, 'File is resolved')
  resolver.close()
end)
test('conflict resolver keeps marker-like lines inside a conflict as content of their side', function()
  local ours = { 'Usage', '=====', '>>> main()', '<<< here', '==========', '== equal', 'main side' }
  local theirs = { 'Usage', '=====', '>>> topic()', '>>>>>>>>> quoted', 'topic side' }
  local alice = resolver_conflict('diff3', 'merge', { ours = ours, theirs = theirs })
  local resolver = require('mylazygit.conflict')
  equal(vim.fn.readfile(a .. '/file.txt')[1]:sub(1, 8), '<<<<<<< ', 'Every line of both sides lies inside the conflict')
  resolver.open('file.txt', alice); action('l')
  equal(vim.api.nvim_buf_get_lines(0, 0, #ours, false), ours, 'Our side is offered whole')
  action('h')
  equal(vim.api.nvim_buf_get_lines(0, 0, #theirs, false), theirs, 'Their side is offered whole')
  save_resolver_and_stop()
  equal(vim.split(command(a, { 'show', ':file.txt' }), '\n'), theirs, 'Chosen side is staged with its marker-like lines')
  equal(alice.repository_state().conflicts, {}, 'File is resolved')
  resolver.close()
end)
test('conflict resolver refuses truncated markers and leaves the real merge unresolved', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local contents = vim.fn.readfile(a .. '/file.txt')
  table.remove(contents)
  vim.fn.writefile(contents, a .. '/file.txt')
  local before, windows = alice.repository_state(), #vim.api.nvim_list_wins()
  resolver.open('file.txt', alice)
  equal(#vim.api.nvim_list_wins(), windows, 'Malformed markers do not expose side choices')
  assert(notifications[#notifications]:find('Malformed conflict markers', 1, true), 'Malformed syntax is explained')
  equal(vim.fn.readfile(a .. '/file.txt'), contents, 'Opening leaves damaged content untouched')
  equal(alice.repository_state(), before, 'Real unmerged index and operation remain unresolved')
  resolver.close()
end)
test('conflict resolver rejects malformed nested duplicate and mismatched marker sections', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  local original = vim.fn.readfile(a .. '/file.txt')
  local damaged = {
    { '<<<<<<< HEAD', 'main side', '<<<<<<<nested', '=======', 'topic side', '>>>>>>> topic' },
    { '<<<<<<< HEAD', 'main side', '||||||| base', 'initial', '||||||| duplicate', 'initial', '=======', 'topic side', '>>>>>>> topic' },
    { '<<<<<<< HEAD', 'main side', '========', 'topic side', '>>>>>>> topic' },
    { '<<<<<<< HEAD', 'main side', '>>>>>>> topic' },
    { '>>>>>>> topic', unpack(original) },
  }
  for _, contents in ipairs(damaged) do
    vim.fn.writefile(contents, a .. '/file.txt')
    local before, windows = alice.repository_state(), #vim.api.nvim_list_wins()
    resolver.open('file.txt', alice)
    equal(#vim.api.nvim_list_wins(), windows, 'Malformed grammar never exposes saveable choices')
    assert(notifications[#notifications]:find('Malformed conflict markers', 1, true), 'Malformed grammar is explained')
    equal(alice.repository_state(), before, 'Malformed sections retain the unmerged file and session state')
    resolver.close()
  end
end)
test('conflict resolver refuses shortened marker sections while preserving ordinary source operators', function()
  local source = { 'main side', '| bitwise', '|| conditional', '==', '<< shift', '>> shift' }
  local alice = resolver_conflict('diff3', 'merge', { ours = source, theirs = { 'topic side' } })
  local resolver = require('mylazygit.conflict')
  local original = vim.fn.readfile(a .. '/file.txt')
  for _, kind in ipairs({ '|', '=', '>', '<' }) do
    for width = 3, 6 do
      local contents = vim.deepcopy(original)
      for i, line in ipairs(contents) do
        if line:sub(1, 7) == string.rep(kind, 7) then
          contents[i] = string.rep(kind, width) .. line:sub(8)
        end
      end
      vim.fn.writefile(contents, a .. '/file.txt')
      local before, windows = alice.repository_state(), #vim.api.nvim_list_wins()
      resolver.open('file.txt', alice)
      equal(#vim.api.nvim_list_wins(), windows, 'Shortened ' .. kind .. ' section exposes no saveable choices')
      assert(notifications[#notifications]:find('Malformed conflict markers', 1, true), 'Shortened markers are explained')
      equal(alice.repository_state(), before, 'Shortened marker sections preserve the unmerged index and content')
      resolver.close()
    end
  end
  vim.fn.writefile(original, a .. '/file.txt')
  resolver.open('file.txt', alice); action('l')
  equal(vim.api.nvim_buf_get_lines(0, 0, #source, false), source, 'Ordinary one/two-character source operators remain selectable')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':file.txt' }), table.concat(source, '\n'), 'Valid source operators are saved without ancestor contamination')
  equal(alice.repository_state().conflicts, {}, 'Valid source still resolves normally')
  resolver.close()
end)
test('conflict resolver refuses shortened ancestor markers with small configured marker widths', function()
  local alice = resolver_conflict('diff3', 'merge')
  local resolver = require('mylazygit.conflict')
  for _, width in ipairs({ 3, 2 }) do
    vim.fn.writefile({ 'file.txt conflict-marker-size=' .. width }, a .. '/.gitattributes')
    command(a, { 'checkout', '--conflict=diff3', '--', 'file.txt' })
    local contents = vim.fn.readfile(a .. '/file.txt')
    for i, line in ipairs(contents) do
      if line:sub(1, width) == string.rep('|', width) then contents[i] = line:sub(2) end
    end
    vim.fn.writefile(contents, a .. '/file.txt')
    local before, windows = alice.repository_state(), #vim.api.nvim_list_wins()
    resolver.open('file.txt', alice)
    equal(#vim.api.nvim_list_wins(), windows, 'Shortened custom ancestor exposes no saveable choices')
    assert(notifications[#notifications]:find('Malformed conflict markers', 1, true), 'Shortened custom markers are explained')
    equal(alice.repository_state(), before, 'Custom shortened ancestor remains unmerged')
    resolver.close()
  end
end)
test('conflict resolver zdiff3 keeps shared context and honors custom marker widths when accepting all theirs', function()
  command(a, { 'config', 'core.quotePath', 'true' })
  vim.fn.writefile({ 'file.txt conflict-marker-size=3' }, a .. '/.gitattributes')
  command(a, { 'add', '.gitattributes' }); command(a, { 'commit', '-m', 'Custom markers' })
  local alice = resolver_conflict('zdiff3', 'merge', {
    ours = { 'shared start', 'main side', 'shared end' },
    theirs = { 'shared start', 'topic side', 'shared end' },
  })
  local resolver = require('mylazygit.conflict')
  resolver.open('file.txt', alice)
  action('A')
  equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'shared start', 'topic side', 'shared end', '' }, 'Zdiff3 context remains outside selected side')
  save_resolver_and_stop()
  equal(command(a, { 'show', ':file.txt' }), 'shared start\ntopic side\nshared end', 'Index has theirs with shared context and no ancestor')
  equal(alice.repository_state().conflicts, {}, 'Zdiff3 file is resolved in session data')
  resolver.close()
end)
test('conflict resolver explains binary conflicts and preserves unresolved content and index', function()
  vim.fn.writefile({ 'initial\nbinary' }, a .. '/file.txt')
  command(a, { 'add', 'file.txt' }); command(a, { 'commit', '-m', 'Binary base' })
  local alice = resolver_conflict('merge', 'merge', { ours = { 'main\nbinary' }, theirs = { 'topic\nbinary' } })
  local resolver = require('mylazygit.conflict')
  local before, contents, windows = alice.repository_state(), vim.fn.readfile(a .. '/file.txt'), #vim.api.nvim_list_wins()
  resolver.open('file.txt', alice)
  assert(notifications[#notifications]:find('Binary conflict', 1, true), 'Binary conflict is explained rather than reported clean')
  equal(#vim.api.nvim_list_wins(), windows, 'Binary conflict exposes no resolution choices')
  equal(vim.fn.readfile(a .. '/file.txt'), contents, 'Binary worktree content is intact')
  equal(alice.repository_state(), before, 'Binary unmerged index and operation remain intact')
  resolver.close()
end)
test('conflict resolver respects binary attributes even when the file contains text', function()
  vim.fn.writefile({ 'file.txt binary' }, a .. '/.gitattributes')
  command(a, { 'add', '.gitattributes' }); command(a, { 'commit', '-m', 'Binary attributes' })
  local alice = resolver_conflict('merge', 'merge')
  local resolver = require('mylazygit.conflict')
  local before = alice.repository_state()
  resolver.open('file.txt', alice)
  assert(notifications[#notifications]:find('Binary conflict', 1, true), 'Git binary attributes are explained even without NUL bytes')
  equal(alice.repository_state(), before, 'Attribute-based binary conflict stays unresolved')
  resolver.close()
end)
test('conflict resolver explains delete modify conflicts without making the file appear resolved', function()
  local alice = git.session(a)
  assert(alice.switch_create('delete-file'))
  command(a, { 'rm', 'file.txt' }); assert(alice.commit('Delete file'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'modified main' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Modify file'))
  assert(not alice.merge('delete-file'), 'Real modify delete conflict created')
  local resolver = require('mylazygit.conflict')
  local before, contents, windows = alice.repository_state(), vim.fn.readfile(a .. '/file.txt'), #vim.api.nvim_list_wins()
  resolver.open('file.txt', alice)
  assert(notifications[#notifications]:find('Delete/modify conflict', 1, true), 'Missing marker sides are explained as unsupported')
  equal(#vim.api.nvim_list_wins(), windows, 'Unsupported delete modify case exposes no side choices')
  equal(vim.fn.readfile(a .. '/file.txt'), contents, 'Surviving side is untouched')
  equal(alice.repository_state(), before, 'Session and unmerged index still show delete modify conflict')
  resolver.close()
end)
test('conflict resolver reads writes and stages in the captured worktree', function()
  local alice = git.session(a)
  assert(alice.switch_create('conflicting'))
  vim.fn.writefile({ 'feature side' }, a .. '/file.txt')
  assert(alice.stage('file.txt'))
  assert(alice.commit('Feature change'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'main side' }, a .. '/file.txt')
  assert(alice.stage('file.txt'))
  assert(alice.commit('Main change'))
  equal(alice.merge('conflicting'), false, 'Real merge conflict created')
  local resolver = require('mylazygit.conflict')
  vim.api.nvim_set_current_dir(b)
  local original_select, submit = vim.ui.select
  vim.ui.select = function(_, _, cb) submit = cb end
  resolver.open('file.txt', alice)
  action('a')
  action('s')
  equal(vim.fn.readfile(a .. '/file.txt')[1], 'main side', 'Resolved Alice file')
  equal(vim.fn.readfile(b .. '/file.txt'), { 'initial' }, 'Bob file unchanged')
  equal(alice.diff({ '--name-only', '--diff-filter=U' }), {}, 'Alice file was staged')
  assert(vim.wait(5000, function() return submit ~= nil end), 'Merge commit prompt shown')
  submit('Commit')
  assert(vim.wait(5000, function() return alice.log(1)[1].message:match('Merge branch') end), 'Alice merge committed')
  equal(git.session(b).log(1)[1].message, 'Initial', 'Bob unchanged by merge continuation')
  vim.ui.select = original_select
end)
test('conflict resolver reports a refused merge commit exactly once', function()
  local alice = resolver_conflict('merge', 'merge')
  vim.fn.writefile({ '#!/bin/sh', 'echo "refused by test hook" >&2', 'exit 1' }, a .. '/.git/hooks/commit-msg')
  vim.fn.setfperm(a .. '/.git/hooks/commit-msg', 'rwx------')
  local resolver = require('mylazygit.conflict')
  local original_select, submit = vim.ui.select
  vim.ui.select = function(_, _, cb) submit = cb end
  resolver.open('file.txt', alice)
  action('a')
  action('s')
  assert(vim.wait(5000, function() return submit ~= nil end), 'Merge commit prompt shown')
  local start = #notifications
  submit('Commit')
  assert(vim.wait(5000, function() return reports(start, 'Merge commit failed') > 0 end), 'Refused merge commit is reported')
  vim.ui.select = original_select
  equal(reports(start, 'Merge commit failed'), 1, 'Failure is reported once')
  equal(reports(start, 'refused by test hook'), 1, 'Git reason accompanies the failure exactly once')
  equal(alice.repository_state().operation, 'merge', 'Refused merge commit leaves the merge to resolve')
end)
test('UI snapshots and actions stay in the original repository after repeated open', function()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.fn.writefile({ 'alice change' }, a .. '/alice-only.txt')
  vim.fn.writefile({ 'bob change' }, b .. '/bob-only.txt')
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  vim.api.nvim_set_current_dir(b)
  plugin.open()
  action('r')
  assert(ui_text():find(a, 1, true), 'Header identifies captured worktree')
  assert(ui_text():match('alice%-only.txt'), 'Snapshot remains Alice')
  assert(not ui_text():match('bob%-only.txt'), 'Bob file absent from Alice snapshot')
  action('gsa')
  equal(git.session(a).parse_status()[1].staged, 'A', 'UI stage targets Alice')
  equal(git.session(b).parse_status()[1].staged, '?', 'UI leaves Bob unstaged')
  ui.close()
end)

test('preview renders a text diff that contains NUL bytes', function()
  local alice = git.session(a)
  -- Git only scans the first 8000 bytes for NUL, so a later one still yields a text diff.
  local padding = string.rep('padding\n', 1200)
  local function write(tail)
    local file = assert(io.open(a .. '/late-nul.dat', 'wb'))
    file:write(padding, tail); file:close()
  end
  write('before\0nul\n')
  assert(alice.stage('late-nul.dat')); assert(alice.commit('Add late NUL'))
  write('after\0nul\n')
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  ui.focus_preview()
  local preview = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  assert(preview:find('-before\0nul', 1, true), 'Preview shows the removed line with its NUL byte')
  assert(preview:find('+after\0nul', 1, true), 'Preview shows the added line with its NUL byte')
  ui.close()
end)

test('temporary checkout return is retained per worktree across cwd changes and reopen', function()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('alice-topic'))
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  ui.focus('commits')
  action('gct')
  equal(alice.current_branch(), nil, 'Alice checkout detaches')
  vim.api.nvim_set_current_dir(b)
  action('gcr')
  equal(alice.current_branch(), 'alice-topic', 'Return restores Alice branch after cwd change')
  equal(bob.current_branch(), 'main', 'Bob branch unchanged')
  ui.focus('commits')
  action('gct')
  ui.close()
  plugin.open()
  action('gcr')
  equal(bob.current_branch(), 'main', 'Alice return point cannot affect Bob')
  ui.close()
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  action('gcr')
  equal(alice.current_branch(), 'alice-topic', 'Reopening Alice retains return point')
  ui.close()
end)

test('in-flight fetch remains bound after cwd changes and another UI session opens', function()
  local alice = git.session(a)
  local bob = git.session(b)
  assert(bob.switch_create('teammate-only'))
  vim.fn.writefile({ 'teammate change' }, b .. '/teammate.txt')
  assert(bob.stage('teammate.txt'))
  assert(bob.commit('Teammate commit'))
  assert(bob.push('origin', 'teammate-only'))
  assert(bob.switch('main'))
  local upload_pack = root .. '/upload-pack'
  local release = root .. '/release-fetch'
  vim.fn.writefile({ '#!/bin/sh', 'while [ ! -f "' .. release .. '" ]; do sleep 0.01; done', 'exec git-upload-pack "$@"' }, upload_pack)
  vim.fn.setfperm(upload_pack, 'rwx------')
  command(a, { 'config', 'remote.origin.uploadpack', upload_pack })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a)
  plugin.open()
  action('f')
  ui.close()
  vim.api.nvim_set_current_dir(b)
  plugin.open()
  local before = ui_text()
  vim.fn.writefile({ 'release' }, release)
  assert(vim.wait(10000, function() return alice.has_remote_branch('origin', 'teammate-only') end), 'Alice fetch completes')
  -- Drain the scheduled completion so a stale redraw cannot hide behind the assertion.
  vim.wait(100, function() return false end)
  equal(ui_text(), before, 'Alice async completion does not redraw Bob UI')
  equal(bob.log(1)[1].message, 'Initial', 'Bob history unchanged')
  ui.close()
end)

test('sessions resolve subdirectories and linked worktrees independently', function()
  vim.fn.mkdir(a .. '/nested', 'p')
  local alice = git.session(a .. '/nested')
  equal(alice.worktree(), a, 'Subdirectory session resolves worktree root')
  local linked = root .. '/linked'
  command(a, { 'worktree', 'add', '-b', 'linked-topic', linked })
  local other = git.session(linked)
  vim.api.nvim_set_current_dir(b)
  vim.fn.writefile({ 'linked change' }, linked .. '/linked.txt')
  assert(other.stage('linked.txt'))
  assert(other.commit('Linked worktree commit'))
  equal(other.log(1)[1].message, 'Linked worktree commit', 'Linked worktree receives commit')
  equal(alice.log(1)[1].message, 'Initial', 'Original worktree branch unchanged')
end)

test('legacy calls and synchronous fallbacks retain compatible invocation context', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'legacy change' }, a .. '/legacy.txt')
  vim.api.nvim_set_current_dir(a)
  assert(git.stage('legacy.txt'))
  assert(git.commit('Legacy commit'))
  local original_system = vim.system
  vim.system = nil
  vim.api.nvim_set_current_dir(b)
  local fetched
  alice.fetch_async('origin', function(ok) fetched = ok end)
  equal(fetched, true, 'Legacy synchronous async fallback fetches captured repository')
  equal(alice.log(1)[1].message, 'Legacy commit', 'Session synchronous reads stay captured')
  equal(git.log(1)[1].message, 'Initial', 'Legacy module calls retain invocation-time cwd semantics')
  vim.system = original_system
end)

test('external commands use the session process directory including synchronous fallback', function()
  local alice = git.session(a)
  local bin = root .. '/bin'
  vim.fn.mkdir(bin, 'p')
  -- Deliver the empty stderr EOF before stdout, as real job callbacks may do.
  vim.fn.writefile({ '#!/bin/sh', 'exec 2>&-', 'sleep 0.05', 'pwd' }, bin .. '/gh')
  vim.fn.setfperm(bin .. '/gh', 'rwx------')
  local original_path, original_system = vim.env.PATH, vim.system
  vim.env.PATH = bin .. ':' .. original_path
  vim.api.nvim_set_current_dir(b)
  local ok, output = alice.create_pull_request({ title = 'Local test' })
  assert(ok)
  equal(output, { a }, 'Synchronous external command runs in Alice')
  local done
  alice.create_pull_request_async({ title = 'Local test' }, function(success, lines)
    assert(success)
    equal(lines, { a }, 'Async external command runs in Alice')
    done = true
  end)
  assert(vim.wait(5000, function() return done end), 'External callback completes')
  vim.system = nil
  alice.create_github_repo_async({}, function(success, lines)
    assert(success)
    equal(lines, { a }, 'External fallback runs in Alice')
  end)
  vim.system, vim.env.PATH = original_system, original_path
  equal(vim.fn.getcwd(), b, 'Execution never changes Neovim cwd')
end)
test('legacy relative paths and dot actions retain invocation subdirectory scope', function()
  local alice = git.session(a)
  vim.fn.mkdir(a .. '/nested', 'p')
  vim.fn.writefile({ 'nested initial' }, a .. '/nested/file.txt')
  assert(alice.stage('nested/file.txt'))
  assert(alice.commit('Nested file'))
  vim.fn.writefile({ 'root change' }, a .. '/file.txt')
  vim.fn.writefile({ 'nested change' }, a .. '/nested/file.txt')
  vim.api.nvim_set_current_dir(a .. '/nested')
  assert(git.stage('file.txt'))
  equal(alice.diff({ '--cached', '--name-only' }), { 'nested/file.txt' }, 'Legacy filename resolves from subdirectory')
  vim.fn.writefile({ 'nested new file' }, a .. '/nested/new.txt')
  assert(git.stage('.'))
  equal(alice.diff({ '--cached', '--name-only' }), { 'nested/file.txt', 'nested/new.txt' }, 'Legacy dot stage excludes root changes')
  assert(alice.stage('file.txt'))
  assert(git.unstage('.'))
  equal(alice.diff({ '--cached', '--name-only' }), { 'file.txt' }, 'Legacy dot unstage leaves root index intact')
  assert(git.restore('.'))
  equal(vim.fn.readfile(a .. '/nested/file.txt'), { 'nested initial' }, 'Legacy dot restore restores nested tracked content')
  equal(vim.fn.readfile(a .. '/file.txt'), { 'root change' }, 'Legacy dot restore leaves root content intact')
  equal(git.session().worktree(), a, 'Explicit session still resolves worktree root')
end)
test('cleanup amend distinguishes private choice and includes existing staged work', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'draft' }, a .. '/draft.txt'); assert(alice.stage('draft.txt')); assert(alice.commit('Private draft'))
  vim.fn.writefile({ 'staged' }, a .. '/staged.txt'); assert(alice.stage('staged.txt'))
  local before = alice.repository_state()
  local target = assert(alice.resolve_cleanup_target('amend'))
  equal(target.publication, 'local-only', 'Only amended commit participates in classification')
  equal(alice.cleanup_target(target, 'Private amended'), false, 'Explicit operation choice required')
  equal(alice.repository_state().head, before.head, 'Unconfirmed cleanup preserves HEAD')
  equal(alice.diff({ '--cached', '--name-only' }), { 'staged.txt' }, 'Unconfirmed cleanup preserves index')
  target.confirmed = true
  assert(alice.cleanup_target(target, 'Private amended'))
  equal(command(a, { 'show', 'HEAD:staged.txt' }), 'staged', 'Amend includes existing staged work')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Successful amend consumes staged work')
end)
test('cleanup published amend retains review expectation through fetch and later publication', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'draft' }, a .. '/topic.txt'); assert(alice.stage('topic.txt')); assert(alice.commit('Published draft'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local reviewed = command(remote, { 'rev-parse', 'refs/heads/topic' })
  local target = assert(alice.resolve_cleanup_target('amend'))
  equal(target.publication, 'published', 'Published commit requires rewrite')
  target.confirmed = true
  equal(alice.cleanup_target(target, 'New message'), false, 'Operation choice alone cannot rewrite published history')
  equal(alice.repository_state().head, reviewed, 'Refusal preserves published HEAD')
  target.rewrite_confirmed = true; assert(alice.cleanup_target(target, 'New message'))
  local teammate = teammate_push(bob); assert(alice.fetch('origin'))
  local publication = assert(git.session(a).resolve_cleanup_publication())
  equal(publication.expected, reviewed, 'A new session retains pre-cleanup remote expectation after fetch')
  publication.confirmed = true
  equal(alice.push_rewrite_target(publication), false, 'Teammate advance rejects stale cleanup lease')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), teammate, 'Teammate history preserved')
end)
test('cleanup refuses unknown evidence and protected published branches across operations', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'second' }, a .. '/second.txt'); assert(alice.stage('second.txt')); assert(alice.commit('Second'))
  command(a, { 'push', 'origin', 'main' }); command(a, { 'branch', 'base', 'HEAD~1' })
  local head, index = alice.repository_state().head, command(a, { 'write-tree' })
  for _, spec in ipairs({ { 'amend', {} }, { 'squash', { count = 1 } }, { 'rebase', { onto = 'base' } } }) do
    local target, reason = alice.resolve_cleanup_target(spec[1], spec[2])
    equal(target, nil, 'Protected published ' .. spec[1] .. ' refused')
    assert(reason:find('Protected branch', 1, true), reason)
  end
  command(a, { 'update-ref', '-d', 'refs/remotes/origin/main' })
  for _, spec in ipairs({ { 'amend', {} }, { 'squash', { count = 1 } }, { 'rebase', { onto = 'base' } } }) do
    local target, reason = alice.resolve_cleanup_target(spec[1], spec[2])
    equal(target, nil, 'Unknown ' .. spec[1] .. ' refused')
    assert(reason:find('unknown', 1, true), reason)
  end
  equal(alice.commit_amend('Unsafe bypass'), false, 'Legacy amend cannot bypass review')
  equal(alice.rebase('base'), false, 'Legacy rebase cannot bypass review')
  equal(alice.repository_state().head, head, 'Refusals preserve HEAD')
  equal(command(a, { 'write-tree' }), index, 'Refusals preserve index')
end)
test('cleanup UI cancels amend squash and rebase without changing refs or staged work', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private.txt'); assert(alice.stage('private.txt')); assert(alice.commit('Private'))
  vim.fn.writefile({ 'staged' }, a .. '/staged.txt'); assert(alice.stage('staged.txt'))
  local head, index = alice.repository_state().head, command(a, { 'write-tree' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_confirm, old_select, old_input, old_prompt = vim.fn.confirm, vim.ui.select, vim.ui.input, vim.fn.prompt_setcallback
  local choices = 0
  vim.fn.confirm = function(message, buttons, default)
    choices = choices + 1
    assert(message:find('unpublished', 1, true), 'Private operation is identified')
    equal(default, 2, 'Cleanup defaults to cancel'); return 2
  end
  vim.ui.select = function(items, opts, cb) cb(items[1]) end
  vim.ui.input = function() error('Cancellation must happen before message input') end
  vim.fn.prompt_setcallback = function() error('Cancellation must happen before amend input') end
  action('A'); action('gss'); action('gbr')
  equal(choices, 3, 'Every cleanup requires an explicit choice')
  equal(alice.repository_state().head, head, 'Cancelled cleanups preserve refs')
  equal(command(a, { 'write-tree' }), index, 'Cancelled cleanups preserve staged content')
  vim.fn.confirm, vim.ui.select, vim.ui.input, vim.fn.prompt_setcallback = old_confirm, old_select, old_input, old_prompt
  ui.close()
end)
test('amend keeps the rest of the message when the subject line is accepted or changed', function()
  local alice = git.session(a)
  vim.fn.writefile({ 'topic' }, a .. '/topic.txt'); assert(alice.stage('topic.txt'))
  command(a, { 'commit', '-m', 'Subject', '-m', 'Body line one\nBody line two', '-m', 'Refs: #12' })
  local message = command(a, { 'log', '-1', '--format=%B' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_confirm, old_prompt, submit = vim.fn.confirm, vim.fn.prompt_setcallback
  vim.fn.confirm = function() return 1 end
  vim.fn.prompt_setcallback = function(_, cb) submit = cb end
  vim.fn.writefile({ 'more' }, a .. '/more.txt'); assert(alice.stage('more.txt'))
  action('A'); assert(submit); submit('Subject')
  equal(command(a, { 'log', '-1', '--format=%B' }), message, 'Accepting the pre-filled subject keeps the whole message')
  equal(alice.diff({ '--cached', '--name-only' }), {}, 'Staged change joins the amended commit')
  submit = nil; action('A'); assert(submit); submit('New subject')
  equal(command(a, { 'log', '-1', '--format=%B' }), 'New subject' .. message:sub(#'Subject' + 1), 'A changed subject keeps the body and trailers')
  vim.fn.confirm, vim.fn.prompt_setcallback = old_confirm, old_prompt
  ui.close()
end)
test('input prompt pre-fills text outside ASCII unchanged', function()
  local default, received = 'Tidy – “names” … åäö’s', nil
  local original_defer = vim.defer_fn
  -- Queue the default text at once instead of after a delay.
  vim.defer_fn = function(fn) fn() end
  require('mylazygit.helpers').centered_input({ prompt = 'Message', default = default }, function(input) received = input end)
  vim.defer_fn = original_defer
  -- The open prompt is in insert mode before the queued text arrives; then confirm with Enter.
  vim.api.nvim_feedkeys('A', 'ni', false)
  vim.api.nvim_feedkeys('\r', 'x', false)
  -- Running the queued keys makes Neovim forget its last message is unfinished; end that line for the runner.
  io.stderr:write('\n')
  equal(received, default, 'Pre-filled text reaches the callback unchanged')
end)
test('squash picker lists the line of history its count runs along, also past a merge commit', function()
  local alice = git.session(a)
  local function commit(name) vim.fn.writefile({ name }, a .. '/' .. name); assert(alice.stage(name)); assert(alice.commit(name)) end
  commit('one')
  assert(alice.switch_create('side')); commit('side'); assert(alice.switch('main'))
  commit('two')
  command(a, { 'merge', '--no-ff', '-m', 'Merge side', 'side' })
  commit('three')
  local base, tree = command(a, { 'rev-parse', 'HEAD~3' }), command(a, { 'rev-parse', 'HEAD^{tree}' })
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_confirm, old_select, old_input, offered = vim.fn.confirm, vim.ui.select, vim.ui.input
  vim.fn.confirm = function() return 1 end
  vim.ui.select = function(items, _, cb) offered = items; cb(items[3]) end
  vim.ui.input = function(opts, cb) cb(opts.default) end
  action('gss')
  equal(vim.tbl_map(function(item) return item.message end, offered), { 'three', 'Merge side', 'two', 'one', 'Initial' }, 'Each row is the commit that many steps back from HEAD')
  equal(command(a, { 'rev-parse', 'HEAD~1' }), base, 'Choosing the third row squashes exactly the three rows shown')
  equal(command(a, { 'rev-parse', 'HEAD^{tree}' }), tree, 'Squash keeps the content, including what the merge brought in')
  equal(command(a, { 'log', '-1', '--format=%s' }), 'two | Merge side | three', 'Default message names the squashed rows')
  vim.fn.confirm, vim.ui.select, vim.ui.input = old_confirm, old_select, old_input
  ui.close()
end)
test('cleanup squash hook failure restores original index and preserves formatter output', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  for _, name in ipairs({ 'one', 'two' }) do
    vim.fn.writefile({ name }, a .. '/' .. name); assert(alice.stage(name)); assert(alice.commit(name))
  end
  vim.fn.writefile({ 'staged' }, a .. '/staged'); assert(alice.stage('staged'))
  local before, tree = alice.repository_state().head, command(a, { 'write-tree' })
  vim.fn.writefile({ '#!/bin/sh', 'printf \"formatted\\n\" > staged', 'git add staged', 'exit 1' }, a .. '/.git/hooks/pre-commit'); vim.fn.setfperm(a .. '/.git/hooks/pre-commit', 'rwxr-xr-x')
  local target = assert(alice.resolve_cleanup_target('squash', { count = 2 })); target.confirmed = true
  equal(target.publication, 'local-only', 'Only selected private commits participate')
  equal(alice.cleanup_target(target, 'Combined'), false, 'Real commit hook rejects squash')
  equal(alice.repository_state().head, before, 'Failed squash restores original branch tip')
  equal(command(a, { 'write-tree' }), tree, 'Failed squash preserves original staged content')
  equal(vim.fn.readfile(a .. '/staged'), { 'formatted' }, 'Failed squash retains hook working-tree output')
  vim.fn.delete(a .. '/.git/hooks/pre-commit')
  target = assert(alice.resolve_cleanup_target('squash', { count = 2 })); target.confirmed = true
  assert(alice.cleanup_target(target, 'Combined'))
  equal(alice.log(2)[1].message, 'Combined', 'Retry creates one combined commit')
  equal(command(a, { 'show', 'HEAD:staged' }), 'staged', 'Squash includes existing staged work')
  equal(command(a, { 'rev-list', '--count', 'origin/topic..HEAD' }), '1', 'Exactly one private commit remains')
end)
test('cleanup published rebase failure exposes recovery and retains original publication lease', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'topic side' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Topic side'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local reviewed = alice.repository_state().head
  assert(alice.switch('main'))
  vim.fn.writefile({ 'main side' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Main side'))
  assert(alice.switch('topic'))
  local target = assert(alice.resolve_cleanup_target('rebase', { onto = 'main' }))
  equal(target.publication, 'published', 'Replayed published commits require rewrite')
  target.confirmed, target.rewrite_confirmed = true, true
  local ok, _, result = alice.cleanup_target(target)
  equal(ok, false, 'Real rebase conflict reported')
  equal(result.state.operation, 'rebase', 'Conflict exposes existing recovery flow')
  vim.fn.writefile({ 'resolved' }, a .. '/file.txt'); assert(alice.stage('file.txt'))
  local done
  alice.recover('rebase', 'continue', function(success) done = success end)
  assert(vim.wait(5000, function() return done ~= nil end)); assert(done)
  local publication = assert(alice.resolve_cleanup_publication())
  equal(publication.expected, reviewed, 'Continue retains pre-rebase reviewed expectation')
  publication.confirmed = true; assert(alice.push_rewrite_target(publication))
  equal(command(remote, { 'show', 'topic:file.txt' }), 'resolved', 'Recovered rewrite published with reviewed lease')
end)
test('cleanup squash classifies published ancestors even when HEAD is private', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'published' }, a .. '/published'); assert(alice.stage('published')); assert(alice.commit('Published'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private'))
  local target = assert(alice.resolve_cleanup_target('squash', { count = 2 }))
  equal(target.publication, 'published', 'Any selected published commit requires explicit rewrite')
  target.confirmed = true
  equal(alice.cleanup_target(target, 'Combined'), false, 'Private HEAD cannot bypass published ancestor review')
  target.rewrite_confirmed = true; assert(alice.cleanup_target(target, 'Combined'))
  equal(command(a, { 'rev-list', '--count', 'HEAD' }), '2', 'Selected published and private commits combined')
end)
test('cleanup private rebase explicitly confirms replay and preserves staged work on refusal', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private'))
  assert(alice.switch('main'))
  vim.fn.writefile({ 'base' }, a .. '/base'); assert(alice.stage('base')); assert(alice.commit('New base'))
  assert(alice.switch('topic'))
  local before = alice.repository_state().head
  local target = assert(alice.resolve_cleanup_target('rebase', { onto = 'main' }))
  equal(target.publication, 'local-only', 'Published common base is not replayed')
  equal(alice.cleanup_target(target), false, 'Private rebase requires explicit choice')
  equal(alice.repository_state().head, before, 'Cancellation preserves ref')
  vim.fn.writefile({ 'staged' }, a .. '/staged'); assert(alice.stage('staged'))
  local tree = command(a, { 'write-tree' })
  target = assert(alice.resolve_cleanup_target('rebase', { onto = 'main' })); target.confirmed = true
  equal(alice.cleanup_target(target), false, 'Git refuses rebase with staged work')
  equal(alice.repository_state().head, before, 'Refusal preserves ref')
  equal(command(a, { 'write-tree' }), tree, 'Refusal preserves staged content')
  assert(alice.unstage('staged')); vim.fn.delete(a .. '/staged')
  target = assert(alice.resolve_cleanup_target('rebase', { onto = 'main' })); target.confirmed = true
  assert(alice.cleanup_target(target))
  equal(command(a, { 'show', 'HEAD:base' }), 'base', 'Private commit replayed over new base')
  equal(alice.resolve_cleanup_publication(), nil, 'Private replay uses ordinary publication')
end)
test('cleanup UI published amend and later gPF retain original expectation after teammate fetch', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'draft' }, a .. '/topic.txt'); assert(alice.stage('topic.txt')); assert(alice.commit('Published topic'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local reviewed = alice.repository_state().head
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  vim.api.nvim_set_current_dir(a); plugin.open()
  local old_confirm, old_prompt, submit = vim.fn.confirm, vim.fn.prompt_setcallback
  local reviews = {}
  vim.fn.confirm = function(message, buttons, default)
    reviews[#reviews + 1] = message
    equal(default, 2, 'Both rewrite choices default to cancel')
    equal(buttons, '&Rewrite\n&Cancel', 'Published operation explicitly chooses Rewrite')
    assert(message:find(reviewed, 1, true), 'Both choices retain original reviewed commit')
    return 1
  end
  vim.fn.prompt_setcallback = function(_, cb) submit = cb end
  action('A'); assert(submit); submit('Rewritten topic')
  assert(notifications[#notifications]:find('pre-cleanup reviewed lease', 1, true), 'Cleanup reports intentional publication path')
  local teammate = teammate_push(bob); assert(alice.fetch('origin'))
  plugin.refresh(); action('gPF')
  assert(vim.wait(5000, function() return notifications[#notifications]:find('Rewrite rejected', 1, true) end), 'Later publication uses stale original lease')
  equal(#reviews, 2, 'Cleanup and publication each require explicit Rewrite choice')
  equal(command(remote, { 'rev-parse', 'refs/heads/topic' }), teammate, 'Later rewrite keeps teammate history')
  vim.fn.confirm, vim.fn.prompt_setcallback = old_confirm, old_prompt; ui.close()
end)
test('cleanup private follow-up keeps an earlier published rewrite publication path', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'draft' }, a .. '/draft'); assert(alice.stage('draft')); assert(alice.commit('Draft'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local reviewed = alice.repository_state().head
  local target = assert(alice.resolve_cleanup_target('amend')); target.confirmed, target.rewrite_confirmed = true, true
  assert(alice.cleanup_target(target, 'Rewrite draft'))
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private follow-up'))
  target = assert(alice.resolve_cleanup_target('amend'))
  equal(target.publication, 'local-only', 'Follow-up commit itself remains private')
  assert(target.rewrite, 'Publication still requires earlier intentional rewrite')
  equal(target.rewrite.expected, reviewed, 'Follow-up retains original remote expectation')
  target.confirmed = true; assert(alice.cleanup_target(target, 'Private amended'))
  local publication = assert(alice.resolve_cleanup_publication()); publication.confirmed = true
  assert(alice.push_rewrite_target(publication))
  equal(alice.resolve_cleanup_publication(), nil, 'Successful publication clears pending cleanup lease')
end)
test('cleanup legacy reviewed entrypoints refuse stale staged intent', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private'))
  local target = assert(alice.resolve_cleanup_target('amend')); target.confirmed = true
  local before = alice.repository_state().head
  vim.fn.writefile({ 'later staged' }, a .. '/later'); assert(alice.stage('later'))
  equal(alice.commit_amend('Stale amend', target), false, 'Legacy reviewed amend revalidates captured index')
  equal(alice.repository_state().head, before, 'Stale reviewed entrypoint preserves HEAD')
  equal(alice.diff({ '--cached', '--name-only' }), { 'later' }, 'Stale reviewed entrypoint preserves newer staged work')
end)
test('cleanup rebase confines updateRefs configuration to the reviewed current branch', function()
  local alice = git.session(a)
  command(a, { 'branch', 'base' }); assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'shared' }, a .. '/shared'); assert(alice.stage('shared')); assert(alice.commit('Shared published history'))
  command(a, { 'branch', '-f', 'main' }); command(a, { 'branch', 'sibling' }); command(a, { 'push', 'origin', 'main' })
  vim.fn.writefile({ 'topic' }, a .. '/topic'); assert(alice.stage('topic')); assert(alice.commit('Published topic'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local protected_before, sibling_before, topic_before = command(a, { 'rev-parse', 'main' }), command(a, { 'rev-parse', 'sibling' }), alice.repository_state().head
  assert(alice.switch('base'))
  vim.fn.writefile({ 'new base' }, a .. '/base'); assert(alice.stage('base')); assert(alice.commit('New base'))
  assert(alice.switch('topic')); command(a, { 'config', 'rebase.updateRefs', 'true' })
  local target = assert(alice.resolve_cleanup_target('rebase', { onto = 'base' })); target.confirmed, target.rewrite_confirmed = true, true
  assert(alice.cleanup_target(target))
  assert(alice.repository_state().head ~= topic_before, 'Reviewed current branch was rebased')
  equal(command(a, { 'rev-parse', 'main' }), protected_before, 'Protected published main remains unchanged')
  equal(command(a, { 'rev-parse', 'sibling' }), sibling_before, 'Other unreviewed branches remain unchanged')
  equal(command(remote, { 'rev-parse', 'main' }), protected_before, 'Published main remains unchanged')
end)
test('merge workflow preserves published feature identity when main advances under rebase configuration', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Published feature'))
  local published = alice.repository_state().head
  command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'main advance' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  local advanced = bob.repository_state().head
  command(a, { 'config', 'pull.rebase', 'true' }); command(a, { 'config', 'merge.ff', 'only' })
  command(a, { 'config', 'branch.topic.mergeOptions', '--no-commit --squash' })
  local ok, _, outcome = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  assert(ok, 'Default shared workflow succeeds without replay')
  equal(command(a, { 'merge-base', published, 'topic' }), published, 'Published feature commit stays reachable')
  equal(command(a, { 'merge-base', advanced, 'topic' }), advanced, 'Feature contains updated main')
  equal(outcome.state.operation, nil, 'Merge configuration cannot leave an uncommitted merge')
  equal(outcome.workflow.remaining, {}, 'All declared steps complete')
  assert(alice.switch('topic')); assert(alice.push_target(assert(alice.resolve_push_target())))
  equal(command(remote, { 'rev-parse', 'topic' }), alice.repository_state().head, 'Ordinary feature push succeeds')
end)
test('merge workflow integrates an unpublished feature with a warning', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Local feature'))
  local feature = alice.repository_state().head
  vim.fn.writefile({ 'advance' }, b .. '/advance'); assert(bob.stage('advance')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  local advanced = bob.repository_state().head
  local ok, output, outcome = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  assert(ok, 'Unpublished feature does not stop the workflow')
  assert(table.concat(output, '\n'):find('not published', 1, true), 'Unpublished feature is warned about')
  equal(#outcome.workflow.warnings, 1, 'Warning is exposed on the workflow outcome')
  equal(outcome.workflow.completed, { 'checkout main', 'fast-forward main main', 'checkout topic', 'merge main into topic', 'checkout main', 'merge feature into main' }, 'Feature synchronization is not reported as a step')
  equal(command(a, { 'merge-base', feature, 'main' }), feature, 'Feature is merged into main')
  equal(command(a, { 'merge-base', advanced, 'main' }), advanced, 'Main contains its upstream')
  equal(command(remote, { 'rev-parse', 'main' }), advanced, 'Workflow does not publish')
end)
test('merge workflow with unpublished feature still refuses dirty work before changing main', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'advance' }, b .. '/advance'); assert(bob.stage('advance')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  vim.fn.writefile({ 'staged' }, a .. '/staged'); assert(alice.stage('staged'))
  local before = alice.repository_state()
  local ok, _, outcome = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Dirty work refuses workflow')
  equal(outcome.state.branch, before.branch, 'Refusal keeps source branch')
  equal(command(a, { 'rev-parse', 'main' }), before.head, 'Main is not updated')
  equal(alice.diff({ '--cached', '--name-only' }), { 'staged' }, 'Refusal keeps staged intent')
  equal(outcome.workflow.completed, {}, 'Nothing completed')
end)
test('merge workflow refuses partial feature upstream configuration', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'config', 'branch.topic.remote', 'origin' })
  local ok, diagnostics, outcome = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Partial upstream is invalid, not unpublished')
  assert(table.concat(diagnostics, '\n'):find('upstream', 1, true), 'Partial upstream is diagnosed')
  equal(outcome.workflow.completed, {}, 'Nothing completed')
end)
test('merge workflow stops on main divergence with accurate completed failed and remaining steps', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' }); assert(alice.switch('main'))
  vim.fn.writefile({ 'local main' }, a .. '/local'); assert(alice.stage('local')); assert(alice.commit('Local main'))
  local local_main = alice.repository_state().head
  vim.fn.writefile({ 'remote main' }, b .. '/remote'); assert(bob.stage('remote')); assert(bob.commit('Remote main')); assert(bob.push('origin', 'main'))
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Divergence refuses main synchronization')
  equal(result.state.head, local_main, 'Local main is not rewritten or merged')
  equal(result.state.operation, nil, 'Fast-forward refusal does not create recovery state')
  equal(result.workflow.completed, { 'checkout main' }, 'Only successful checkout completed')
  equal(result.workflow.failed, 'fast-forward main main', 'Failed synchronization identified')
  equal(result.workflow.remaining[1], 'checkout topic', 'Remaining steps exclude the failed step')
  equal(command(remote, { 'rev-parse', 'main' }), bob.repository_state().head, 'No incomplete workflow publication')
end)
test('merge workflow explicit private rebase uses confirmed cleanup and ordinary publication', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private feature'))
  local original = alice.repository_state().head
  vim.fn.writefile({ 'main advance' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  local reviewed
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function(target)
    reviewed = target; target.confirmed = true; return true
  end })
  assert(ok, 'Explicit reviewed private replay succeeds')
  assert(reviewed, 'Workflow requests cleanup review')
  equal(reviewed.publication, 'local-only', 'Cleanup distinguishes unpublished commits')
  assert(command(a, { 'merge-base', original, 'topic' }) ~= original, 'Explicit rebase replaces private commit')
  equal(result.workflow.publication, 'ordinary', 'Private replay reports ordinary publication')
  assert(alice.switch('topic')); assert(alice.push_target(assert(alice.resolve_push_target())))
end)
test('merge workflow UI offers explicit integration choice and cancellation preserves refs and index', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'staged' }, a .. '/staged'); assert(alice.stage('staged'))
  local before = alice.repository_state()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup({ merge_workflow = { main_branch = 'main' } }); vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, choices = vim.ui.select, nil
  vim.ui.select = function(items, opts, cb)
    if opts.prompt:find('integration', 1, true) then choices = items; cb(nil) else cb('topic') end
  end
  action('gbw')
  vim.ui.select = old_select; ui.close()
  assert(choices, 'Workflow offers integration mode before changing branches')
  assert(choices[1]:find('Merge', 1, true), 'History-preserving merge is first choice')
  assert(choices[2]:find('Rebase', 1, true), 'Rebase requires a separate explicit choice')
  equal(alice.repository_state().refs, before.refs, 'Cancellation preserves refs')
  equal(alice.repository_state().index, before.index, 'Cancellation preserves index')
end)
test('merge workflow callback failure identifies the failed step instead of losing progress', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private'))
  local ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function() error('Review provider failed') end })
  equal(ok, false, 'External review failure stops workflow')
  assert(table.concat(diagnostics, '\n'):find('Review provider failed', 1, true), 'Review failure remains visible')
  equal(result.workflow.failed, 'rebase topic', 'Failed reviewed operation remains identified')
  equal(#result.workflow.completed, 4, 'Successful synchronization stays accurately reported')
  equal(result.workflow.remaining[1], 'checkout main', 'No integration step after review failure ran')
  equal(result.state.branch, 'refs/heads/topic', 'Current feature branch remains available for inspection')
end)
test('merge workflow merges divergent feature tips preserving both teammates for ordinary push', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  command(b, { 'fetch', 'origin' }); assert(bob.switch_remote('origin/topic'))
  vim.fn.writefile({ 'alice' }, a .. '/alice'); assert(alice.stage('alice')); assert(alice.commit('Alice feature'))
  local ours = alice.repository_state().head
  vim.fn.writefile({ 'bob' }, b .. '/bob'); assert(bob.stage('bob')); assert(bob.commit('Bob feature')); assert(bob.push('origin', 'topic'))
  local theirs = bob.repository_state().head
  command(a, { 'tag', 'main', ours }); command(a, { 'tag', 'topic', ours })
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  assert(ok, 'Divergent feature work merges successfully')
  equal(command(a, { 'merge-base', ours, 'refs/heads/topic' }), ours, 'Alice commit preserved')
  equal(command(a, { 'merge-base', theirs, 'refs/heads/topic' }), theirs, 'Bob published commit preserved')
  equal(result.state.operation, nil, 'No unfinished merge remains')
  assert(alice.switch('topic')); assert(alice.push_target(assert(alice.resolve_push_target())))
  equal(command(remote, { 'rev-parse', 'topic' }), alice.repository_state().head, 'Merged feature publishes normally')
end)
test('merge workflow reviewed published replay retains its original lease after teammate fetch', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Published feature'))
  local published = alice.repository_state().head
  command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'main' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function(target)
    equal(target.publication, 'published', 'Workflow classifies published replacement')
    equal(target.rewrite.expected, published, 'Review captures original published feature tip')
    target.confirmed, target.rewrite_confirmed = true, true; return true
  end })
  assert(ok, 'Deliberate reviewed rewrite integrates')
  equal(result.workflow.publication, 'reviewed-rewrite', 'Caller is told to publish feature with retained lease')
  assert(alice.switch('topic'))
  command(b, { 'fetch', 'origin' }); assert(bob.switch_remote('origin/topic'))
  vim.fn.writefile({ 'teammate' }, b .. '/teammate'); assert(bob.stage('teammate')); assert(bob.commit('Teammate after review')); assert(bob.push('origin', 'topic'))
  local teammate = bob.repository_state().head
  assert(alice.fetch('origin'))
  local target = assert(alice.resolve_cleanup_publication()); equal(target.expected, published, 'Fetch does not renew workflow lease')
  target.confirmed = true
  equal(alice.push_rewrite_target(target), false, 'Later publication refuses teammate advance')
  equal(command(remote, { 'rev-parse', 'topic' }), teammate, 'Teammate history remains unchanged')
end)
test('merge workflow refuses protected or unknown feature replay without requesting rewrite consent', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Published feature'))
  command(a, { 'push', '-u', 'origin', 'topic' })
  local published, prompts = alice.repository_state().head, 0
  local opts = { main_branch = 'main', feature_branch = 'topic', mode = 'rebase', protected = { 'topic' }, review_cleanup = function() prompts = prompts + 1; return true end }
  local ok, diagnostics, result = alice.merge_workflow(opts)
  equal(ok, false, 'Protected published feature cannot replay')
  assert(table.concat(diagnostics, '\n'):find('Protected branch', 1, true), 'Protected refusal is explicit')
  equal(result.workflow.failed, 'rebase topic', 'Refusal identifies replay step')
  equal(command(a, { 'rev-parse', 'topic' }), published, 'Protected feature unchanged')
  local fork = root .. '/fork.git'; command(root, { 'init', '--bare', fork }); assert(alice.remote_add('fork', fork))
  command(a, { 'config', 'branch.topic.pushRemote', 'fork' }); opts.protected = {}
  ok, diagnostics = alice.merge_workflow(opts)
  equal(ok, false, 'Missing push publication evidence refuses replay')
  assert(table.concat(diagnostics, '\n'):find('unknown', 1, true), 'Unknown refusal is explicit')
  equal(prompts, 0, 'Refused history never offers rewrite consent')
  equal(command(a, { 'rev-parse', 'topic' }), published, 'Unknown feature unchanged')
end)
test('merge workflow rebase cancellation reports synchronized work without replay or publication', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Published feature')); command(a, { 'push', '-u', 'origin', 'topic' })
  local published = alice.repository_state().head
  vim.fn.writefile({ 'advance' }, b .. '/advance'); assert(bob.stage('advance')); assert(bob.commit('Main advance')); assert(bob.push('origin', 'main'))
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function() return false end })
  equal(ok, false, 'Cancelled replay does not complete workflow')
  equal(result.status, 'cancelled', 'Cancellation is distinguished from conflict')
  equal(result.workflow.completed, { 'checkout main', 'fast-forward main main', 'checkout topic', 'merge feature upstream topic' }, 'Already synchronized work remains explicit')
  equal(result.workflow.failed, 'rebase topic', 'Replay did not run')
  equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'No later step ran')
  equal(command(a, { 'rev-parse', 'topic' }), published, 'Cancelled review preserves feature identity')
  equal(command(remote, { 'rev-parse', 'topic' }), published, 'Cancellation never publishes')
  equal(command(a, { 'rev-parse', 'main' }), bob.repository_state().head, 'Completed main synchronization is retained')
end)
test('merge workflow real main integration conflict stops on feature with unresolved index and remaining work', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Feature change')); command(a, { 'push', '-u', 'origin', 'topic' })
  local feature = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/file.txt'); assert(bob.stage('file.txt')); assert(bob.commit('Main change')); assert(bob.push('origin', 'main'))
  local main = bob.repository_state().head
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Conflicted integration stops')
  equal(result.state.operation, 'merge', 'Real merge operation is exposed')
  equal(result.state.branch, 'refs/heads/topic', 'Feature stays selected for conflict resolution')
  equal(result.state.conflicts, { 'file.txt' }, 'Unmerged index remains visible')
  equal(result.workflow.failed, 'merge main into topic', 'Conflicted step identified')
  equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'Final integration does not run')
  equal(command(a, { 'rev-parse', 'main' }), main, 'Main contains only completed synchronization')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Conflict never publishes feature')
end)
test('merge workflow commit hook rejection never reports an uncommitted merge as complete', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Feature')); command(a, { 'push', '-u', 'origin', 'topic' })
  local feature = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main')); assert(bob.push('origin', 'main'))
  vim.fn.writefile({ '#!/bin/sh', 'echo "reject integration" >&2', 'exit 1' }, a .. '/.git/hooks/pre-merge-commit')
  vim.fn.setfperm(a .. '/.git/hooks/pre-merge-commit', 'rwxr-xr-x')
  local ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Real hook rejection stops workflow')
  assert(table.concat(diagnostics, '\n'):find('reject integration', 1, true), 'Hook error is returned')
  equal(result.state.operation, 'merge', 'Uncommitted merge requires recovery')
  equal(result.workflow.failed, 'merge main into topic', 'Failed commit step not counted complete')
  equal(#result.workflow.completed, 4, 'Only successful earlier steps completed')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Rejected commit never publishes')
end)
test('merge workflow explicit published replay conflict preserves its lease and stops remaining integration', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Published feature')); command(a, { 'push', '-u', 'origin', 'topic' })
  local feature = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/file.txt'); assert(bob.stage('file.txt')); assert(bob.commit('Main')); assert(bob.push('origin', 'main'))
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function(target)
    target.confirmed, target.rewrite_confirmed = true, true; return true
  end })
  equal(ok, false, 'Reviewed rebase conflicts honestly')
  equal(result.state.operation, 'rebase', 'Actual rebase recovery state returned')
  equal(result.workflow.failed, 'rebase topic', 'Replay step stops workflow')
  equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'No later integration runs')
  equal(result.workflow.publication, 'reviewed-rewrite', 'Recovery retains deliberate publication path')
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local completed; git.session(a).recover('rebase', 'continue', function(success, _, outcome) completed = { success, outcome } end)
  assert(vim.wait(5000, function() return completed ~= nil end)); assert(completed[1])
  equal(completed[2].state.branch, 'refs/heads/main', 'Deliberate recovery advances remaining integration across sessions')
  equal(completed[2].workflow.remaining, {}, 'Recovered workflow finishes all remaining steps')
  assert(alice.switch('topic'))
  equal(alice.resolve_cleanup_publication().expected, feature, 'Manual recovery retains original lease')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Recovery does not publish workflow')
end)
test('merge workflow missing invalid and deleted synchronization targets never silently skip', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  local before = alice.repository_state()
  command(a, { 'config', '--unset', 'branch.main.remote' })
  local ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Missing main upstream refuses workflow')
  equal(result.workflow.completed, {}, 'No synchronization skipped')
  equal(result.state.refs, before.refs, 'Missing target preserves local refs')
  command(a, { 'config', 'branch.main.remote', 'origin' }); command(a, { 'config', 'branch.topic.merge', 'refs/tags/not-a-branch' })
  ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Invalid branch namespace refuses workflow')
  assert(table.concat(diagnostics, '\n'):find('refs/heads/', 1, true), 'Invalid source has actionable diagnosis')
  equal(result.workflow.completed, {}, 'Invalid feature target refuses before updating main')
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/topic' }); command(b, { 'push', 'origin', '--delete', 'topic' })
  ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Deleted remote synchronization ref stops')
  equal(result.workflow.failed, 'merge feature upstream topic', 'Actual failed fetch is identified')
  equal(result.workflow.remaining[1], 'merge main into topic', 'Integration cannot continue after failed fetch')
  equal(command(a, { 'rev-parse', 'topic' }), before.head, 'Missing live target cannot consume stale tracking history')
end)
test('merge workflow legacy rebase arguments and dirty work cannot silently change default integration', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  local before = alice.repository_state()
  local ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', rebase_args = { '-i' } })
  equal(ok, false, 'Legacy rebase customization needs an explicit new choice')
  assert(table.concat(diagnostics, '\n'):find('no longer supported', 1, true), 'Migration is actionable')
  equal(result.workflow.completed, {}, 'Legacy config cannot cause an unreviewed replay')
  command(a, { 'config', 'merge.autoStash', 'true' }); command(a, { 'config', 'rebase.autoStash', 'true' })
  vim.fn.writefile({ 'staged' }, a .. '/staged'); assert(alice.stage('staged'))
  local staged = command(a, { 'write-tree' })
  ok, diagnostics, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  equal(ok, false, 'Dirty index requires explicit user preparation')
  equal(result.workflow.completed, {}, 'Autostash configuration cannot advance workflow')
  equal(result.state.refs, before.refs, 'Dirty work preserves refs')
  equal(command(a, { 'write-tree' }), staged, 'Dirty refusal preserves original index')
  equal(alice.stash_list(), {}, 'No automatic stash is created')
end)
test('merge workflow UI deliberate published replay reviews cleanup and reports feature publication', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Published feature')); command(a, { 'push', '-u', 'origin', 'topic' })
  local published = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main')); assert(bob.push('origin', 'main'))
  local review, old_select = nil, vim.ui.select
  local close = open_rewrite_ui({ merge_workflow = { main_branch = 'main' } }, function(message, choices, default)
    review = message; equal(default, 2, 'Published cleanup still defaults to cancellation')
    assert(choices:find('Rewrite', 1, true), 'Published replay explicitly requires Rewrite'); return 1
  end)
  vim.ui.select = function(items, opts, cb) cb(opts.prompt:find('integration', 1, true) and items[2] or 'topic') end
  local start = #notifications
  action('gbw'); vim.ui.select = old_select; close()
  assert(review and review:find(published, 1, true), 'Review identifies original published commit')
  local messages = table.concat(vim.list_slice(notifications, start + 1), '\n')
  assert(messages:find('gPF', 1, true) and messages:find('pre-cleanup reviewed lease', 1, true), 'UI reports retained feature publication path')
  equal(command(remote, { 'rev-parse', 'topic' }), published, 'UI integration does not auto-publish rewrite')
end)
test('merge workflow UI conflict reports current state incomplete steps and manual recovery', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); assert(alice.stage('file.txt')); assert(alice.commit('Feature')); command(a, { 'push', '-u', 'origin', 'topic' })
  local feature = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/file.txt'); assert(bob.stage('file.txt')); assert(bob.commit('Main')); assert(bob.push('origin', 'main'))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup({ merge_workflow = { main_branch = 'main' } }); vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select = vim.ui.select
  vim.ui.select = function(items, opts, cb) cb(opts.prompt:find('integration', 1, true) and items[1] or 'topic') end
  local start = #notifications
  action('gbw'); vim.ui.select = old_select
  local messages = table.concat(vim.list_slice(notifications, start + 1), '\n')
  assert(messages:find('Failed: merge main into topic', 1, true), 'UI identifies exact failed step')
  assert(messages:find('Remaining: checkout main; merge feature into main', 1, true), 'UI reports remaining integration')
  assert(messages:find('Current branch: refs/heads/topic', 1, true), 'UI reports current branch')
  assert(messages:find('recover with gx', 1, true), 'UI points to manual conflict recovery')
  assert(not messages:find('Merge workflow completed', 1, true), 'UI never announces false completion')
  assert(ui_text():find('Recovery: merge', 1, true), 'UI refresh shows interrupted merge')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Incomplete UI workflow never publishes')
  ui.close()
end)
test('merge workflow replay cannot bypass private operation or published Rewrite confirmation', function()
  local alice = git.session(a)
  assert(alice.switch_create('topic')); command(a, { 'push', '-u', 'origin', 'topic' })
  vim.fn.writefile({ 'private' }, a .. '/private'); assert(alice.stage('private')); assert(alice.commit('Private'))
  local private = alice.repository_state().head
  local opts = { main_branch = 'main', feature_branch = 'topic', mode = 'rebase', review_cleanup = function() return true end }
  equal(alice.merge_workflow(opts), false, 'Choosing replay alone cannot bypass explicit private cleanup confirmation')
  equal(command(a, { 'rev-parse', 'topic' }), private, 'Unconfirmed private history unchanged')
  command(a, { 'push', 'origin', 'topic' })
  opts.review_cleanup = function(target) target.confirmed = true; return true end
  equal(alice.merge_workflow(opts), false, 'Published history additionally requires Rewrite confirmation')
  equal(command(a, { 'rev-parse', 'topic' }), private, 'Published history unchanged without Rewrite')
end)
test('merge workflow resolves slash remotes and differently named full upstream refs', function()
  local alice, bob = git.session(a), git.session(b)
  command(a, { 'remote', 'rename', 'origin', 'team/upstream' })
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/feature'); assert(alice.stage('feature')); assert(alice.commit('Feature'))
  local feature = alice.repository_state().head
  command(a, { 'push', '-u', 'team/upstream', 'refs/heads/topic:refs/heads/shared-feature' })
  vim.fn.writefile({ 'main' }, b .. '/main'); assert(bob.stage('main')); assert(bob.commit('Main')); assert(bob.push('origin', 'main'))
  assert(alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' }))
  equal(command(a, { 'merge-base', feature, 'topic' }), feature, 'Full mapped source preserves feature history')
  assert(alice.switch('topic')); assert(alice.push_target(assert(alice.resolve_push_target())))
  equal(command(remote, { 'rev-parse', 'shared-feature' }), alice.repository_state().head, 'Ordinary push follows mapped remote branch')
end)
-- Recovery exercises the public session and real Git state, including reopened sessions.
local function workflow_conflict(mode, files)
  local alice, bob = git.session(a), git.session(b)
  if files then
    for _, file in ipairs(files) do vim.fn.writefile({ 'initial' }, a .. '/' .. file) end
    command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Conflict bases' }); command(a, { 'push', 'origin', 'main' }); command(b, { 'pull', '--ff-only' })
  end
  files = files or { 'file.txt' }
  assert(alice.switch_create('topic'))
  for _, file in ipairs(files) do vim.fn.writefile({ 'feature' }, a .. '/' .. file) end
  command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Feature' }); command(a, { 'push', '-u', 'origin', 'topic' })
  local feature = alice.repository_state().head
  for _, file in ipairs(files) do vim.fn.writefile({ 'main' }, b .. '/' .. file) end
  command(b, { 'add', '.' }); command(b, { 'commit', '-m', 'Main' }); command(b, { 'push', 'origin', 'main' })
  local main = bob.repository_state().head
  local ok, _, outcome = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = mode,
    review_cleanup = function(target) target.confirmed, target.rewrite_confirmed = true, true; return true end })
  assert(not ok and outcome.state.operation, 'Fixture leaves an interrupted workflow')
  return alice, feature, main, outcome
end
local function recover_wait(repo, operation, choice, opts)
  local result
  repo.recover(operation, choice, function(ok, output, outcome) result = { ok, output, outcome } end, opts)
  assert(vim.wait(5000, function() return result ~= nil end), 'Recovery finishes')
  return unpack(result)
end
test('workflow recovery stops remaining integration when resolution leaves unrelated dirty work', function()
  local alice, feature, main = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  vim.fn.writefile({ 'keep my work' }, a .. '/untracked')
  local ok, output, result = recover_wait(git.session(a), 'merge', 'continue')
  equal(ok, true, 'Explicit recovery can finish the active merge')
  equal(result.state.operation, nil, 'Git operation completed')
  equal(result.state.branch, 'refs/heads/topic', 'Unrelated work prevents advancing integration')
  equal(result.workflow.status, 'stopped', 'Plan clearly reports stopped remaining work')
  equal(command(a, { 'rev-parse', 'main' }), main, 'Main remains at synchronized tip')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Dirty recovery cannot publish')
  assert(table.concat(output, '\n'):find('remaining steps were not run', 1, true), 'Stopped recovery explains remaining work')
end)
test('workflow recovery UI explains continuation and abort effects and keeps cancellation inspectable after reopen', function()
  local alice, feature, main = workflow_conflict()
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup({ merge_workflow = { main_branch = 'main' } }); vim.api.nvim_set_current_dir(a); plugin.open()
  assert(ui_text():find('Remaining: checkout main; merge feature into main', 1, true), 'Reopened UI shows remembered remaining work')
  local before = alice.repository_state()
  local old_select, pending, prompt = vim.ui.select
  vim.ui.select = function(items, opts, cb) pending, prompt = cb, opts.prompt; equal(items[#items], 'cancel', 'Recovery offers explicit cancellation') end
  action('gx')
  assert(prompt:find('completed synchronization', 1, true), 'Abort effects distinguish already completed work')
  assert(prompt:find('remaining workflow steps', 1, true), 'Continue effects explain plan resumption')
  pending('cancel')
  equal(alice.repository_state(), before, 'Cancellation preserves refs and unresolved index')
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  vim.ui.select = function(_, _, cb) cb('continue') end
  action('gx')
  assert(vim.wait(5000, function() return alice.repository_state().workflow.status == 'complete' end), 'UI continuation finishes integration')
  assert(ui_text():find('Branch: main', 1, true), 'UI shows resulting branch')
  assert(ui_text():find('Remaining: none', 1, true), 'UI shows completed remaining work')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'UI recovery leaves publication manual')
  equal(command(remote, { 'rev-parse', 'main' }), main, 'Main integration is not published')
  vim.ui.select = old_select; ui.close()
end)
test('workflow recovery waits for every conflicted file and resolves through the visible resolver confirmation', function()
  local alice, feature = workflow_conflict(nil, { 'file.txt', 'other.txt' })
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local before = alice.repository_state()
  local ok, _, result = recover_wait(alice, 'merge', 'continue')
  equal(ok, false, 'Incomplete conflict resolution cannot continue')
  equal(result.state.conflicts, { 'other.txt' }, 'Remaining unmerged file is inspectable')
  equal(result.workflow.status, 'paused', 'Workflow remains recoverable')
  equal(result.state.head, before.head, 'Incomplete continuation preserves HEAD')
  local resolver, original_select, prompt = require('mylazygit.conflict'), vim.ui.select
  vim.ui.select = function(_, opts, cb) prompt = opts.prompt; cb('Commit') end
  resolver.open('other.txt', git.session(a)); action('a'); action('s')
  assert(vim.wait(5000, function() return alice.repository_state().workflow.status == 'complete' end), 'Resolver continuation resumes remaining workflow')
  assert(prompt:find('Remaining workflow steps resume', 1, true), 'Resolver explains continued integration')
  equal(alice.repository_state().branch, 'refs/heads/main', 'Final integration selects main')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Resolver continuation cannot auto-publish')
  vim.ui.select = original_select; resolver.close()
end)
test('workflow recovery pauses again when synchronized feature conflicts with main at the next step', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  vim.fn.writefile({ 'feature' }, a .. '/file.txt'); command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Feature' }); command(a, { 'push', '-u', 'origin', 'topic' })
  command(b, { 'fetch', 'origin' }); command(b, { 'switch', '-c', 'topic', '--track', 'origin/topic' })
  vim.fn.writefile({ 'teammate' }, b .. '/file.txt'); command(b, { 'add', '.' }); command(b, { 'commit', '-m', 'Teammate feature' }); command(b, { 'push', 'origin', 'topic' })
  local published = bob.repository_state().head
  command(b, { 'switch', 'main' }); vim.fn.writefile({ 'main' }, b .. '/file.txt'); command(b, { 'add', '.' }); command(b, { 'commit', '-m', 'Main' }); command(b, { 'push', 'origin', 'main' })
  vim.fn.writefile({ 'local feature' }, a .. '/file.txt'); command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Local feature' })
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' })
  assert(not ok); equal(result.workflow.failed, 'merge feature upstream topic', 'First failure is feature synchronization')
  assert(alice.resolve_conflict('file.txt', { 'synced feature' }))
  ok, _, result = recover_wait(git.session(a), 'merge', 'continue')
  equal(ok, false, 'Next integration conflict pauses recovery again')
  equal(result.workflow.failed, 'merge main into topic', 'Next failing step is identified')
  equal(result.workflow.completed[4], 'merge feature upstream topic', 'First conflicted step now counts complete')
  equal(result.state.conflicts, { 'file.txt' }, 'Next conflict has its own unresolved index')
  assert(alice.resolve_conflict('file.txt', { 'integrated' }))
  ok, _, result = recover_wait(git.session(a), 'merge', 'continue')
  assert(ok); equal(#result.workflow.completed, 7, 'All seven steps complete once')
  equal(result.workflow.remaining, {}, 'No work remains after second deliberate continuation')
  equal(command(remote, { 'rev-parse', 'topic' }), published, 'Neither continuation publishes')
end)
test('workflow recovery keeps a repeated rebase conflict paused until its next deliberate continuation', function()
  local alice, bob = git.session(a), git.session(b)
  assert(alice.switch_create('topic'))
  for _, value in ipairs({ 'feature one', 'feature two' }) do
    vim.fn.writefile({ value }, a .. '/file.txt'); command(a, { 'add', '.' }); command(a, { 'commit', '-m', value })
  end
  command(a, { 'push', '-u', 'origin', 'topic' }); local published = alice.repository_state().head
  vim.fn.writefile({ 'main' }, b .. '/file.txt'); command(b, { 'add', '.' }); command(b, { 'commit', '-m', 'Main' }); command(b, { 'push', 'origin', 'main' })
  local ok, _, result = alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic', mode = 'rebase',
    review_cleanup = function(target) target.confirmed, target.rewrite_confirmed = true, true; return true end })
  assert(not ok); local first_id = result.state.operation_id
  assert(alice.resolve_conflict('file.txt', { 'first resolution' }))
  ok, _, result = recover_wait(git.session(a), 'rebase', 'continue')
  equal(ok, false, 'Git reports conflict in next replayed commit')
  equal(result.state.operation, 'rebase', 'Further rebase remains recoverable')
  assert(result.state.operation_id ~= first_id, 'New stopped commit has its own recovery identity')
  equal(#result.workflow.completed, 4, 'Entire rebase step remains unfinished')
  assert(alice.resolve_conflict('file.txt', { 'second resolution' }))
  ok, _, result = recover_wait(git.session(a), 'rebase', 'continue')
  assert(ok); equal(result.workflow.status, 'complete', 'Last replay resumes remaining integration')
  equal(command(remote, { 'rev-parse', 'topic' }), published, 'Repeated recovery cannot publish reviewed rewrite')
end)
test('workflow recovery stops stale synchronization mappings while recording the completed Git operation', function()
  local alice, feature, main = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  command(a, { 'config', 'branch.topic.merge', 'refs/heads/main' })
  local ok, output, result = recover_wait(git.session(a), 'merge', 'continue')
  assert(ok); equal(result.state.operation, nil, 'Recovery finishes selected Git operation')
  equal(result.state.branch, 'refs/heads/topic', 'Changed synchronization mapping prevents remaining integration')
  equal(result.workflow.status, 'stopped', 'Stale plan cannot advance')
  equal(result.workflow.completed[5], 'merge main into topic', 'Successfully recovered step counts complete even when remaining plan is stale')
  equal(result.workflow.failed, nil, 'Recovered operation is no longer reported failed')
  equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'Stopped remaining work stays inspectable')
  assert(table.concat(output, '\n'):find('prerequisites changed', 1, true), 'Recovery explains stopped stale plan')
  equal(command(a, { 'rev-parse', 'main' }), main, 'Changed plan does not advance main')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Stale plan never publishes')
end)
test('workflow recovery failed continuation remains recoverable without advancing remaining work', function()
  local alice, feature, main = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  vim.fn.writefile({ '#!/bin/sh', 'echo "commit refused" >&2', 'exit 1' }, a .. '/.git/hooks/pre-commit')
  vim.fn.setfperm(a .. '/.git/hooks/pre-commit', 'rwxr-xr-x')
  local ok, output, result = recover_wait(git.session(a), 'merge', 'continue')
  equal(ok, false, 'Git commit hook can reject continuation')
  equal(result.workflow.status, 'paused', 'Rejected continuation preserves recoverable plan')
  equal(result.state.operation, 'merge', 'Active merge remains visible')
  equal(result.state.conflicts, {}, 'Staged resolution stays intact for retry')
  equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'Failure never falls through')
  assert(table.concat(output, '\n'):find('commit refused', 1, true), 'Actual failure is returned')
  equal(command(a, { 'rev-parse', 'main' }), main, 'Failed continuation leaves synchronized main alone')
  vim.fn.delete(a .. '/.git/hooks/pre-commit')
  ok, _, result = recover_wait(git.session(a), 'merge', 'continue')
  assert(ok); equal(result.workflow.status, 'complete', 'User can retry after fixing the failure')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Failure and retry leave publication manual')
end)
for _, mode in ipairs({ 'merge', 'rebase' }) do
  test('workflow recovery abort preserves previously completed synchronization during ' .. mode, function()
    local alice, feature, main = workflow_conflict(mode)
    local ok, _, result = recover_wait(git.session(a), mode, 'abort')
    assert(ok); equal(result.workflow.status, 'aborted', 'Abort terminates remembered plan')
    equal(result.state.operation, nil, 'Git abort clears the interrupted operation')
    equal(result.state.branch, 'refs/heads/topic', 'Git restores the feature branch')
    equal(result.state.head, feature, 'Git restores the start of this integration operation')
    equal(result.state.index, '', 'Abort clears resolution index')
    equal(command(a, { 'rev-parse', 'main' }), main, 'Earlier main fast-forward remains intact')
    equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'Unperformed steps remain explicitly reported')
    equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Abort does not publish or roll back synchronization')
  end)
end
test('workflow recovery rejects stale operation confirmation and cannot continue its replacement', function()
  local alice = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup({ merge_workflow = { main_branch = 'main' } }); vim.api.nvim_set_current_dir(a); plugin.open()
  local old_select, pending = vim.ui.select
  vim.ui.select = function(_, _, cb) pending = cb end
  action('gx'); assert(pending)
  command(a, { 'merge', '--abort' })
  command(a, { 'switch', '-c', 'replacement', 'main' })
  vim.fn.writefile({ 'replacement' }, a .. '/file.txt'); command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Replacement' })
  command(a, { 'switch', 'topic' }); assert(not alice.merge('replacement'))
  assert(alice.resolve_conflict('file.txt', { 'replacement resolution' }))
  local before = alice.repository_state()
  pending('continue')
  equal(alice.repository_state(), before, 'Stale recovery choice cannot commit replacement merge')
  vim.ui.select = old_select; ui.close()
end)
test('workflow recovery stops when a selected branch ref changes before continuation', function()
  local alice, feature = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  command(a, { 'update-ref', 'refs/heads/main', feature })
  local ok, _, result = recover_wait(git.session(a), 'merge', 'continue')
  assert(ok); equal(result.workflow.status, 'stopped', 'Changed main ref invalidates remaining integration')
  equal(result.state.branch, 'refs/heads/topic', 'Stale refs prevent checkout and merge into main')
  equal(command(a, { 'rev-parse', 'main' }), feature, 'Recovery preserves externally changed ref')
end)
test('workflow recovery in a new editor process finishes Git without persisting the integration plan', function()
  local alice, feature, main = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local script = root .. '/restart.lua'
  vim.fn.writefile({
    'vim.opt.runtimepath:prepend(' .. vim.inspect(plugin_root) .. ')',
    'local repo = require("mylazygit.git").session(' .. vim.inspect(a) .. ')',
    'assert(repo.repository_state().workflow == nil, "Workflow plans are absent after restart")',
    'local result; repo.recover("merge", "continue", function(ok, _, outcome) result = { ok, outcome } end)',
    'assert(vim.wait(5000, function() return result ~= nil end))',
    'assert(result[1] and result[2].workflow == nil)',
    'assert(result[2].state.branch == "refs/heads/topic", "Restart does not resume remembered integration")',
    'vim.cmd("qa!")',
  }, script)
  local restarted = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', script }, { text = true, env = { NVIM_LOG_FILE = root .. '/restarted-nvim.log' } }):wait()
  equal(restarted.code, 0, 'New editor session can explicitly recover Git without a saved workflow: ' .. (restarted.stderr or ''))
  equal(command(a, { 'rev-parse', 'main' }), main, 'Restart recovery leaves remaining integration untouched')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Restart cannot auto-publish')
end)
test('workflow recovery keeps previously reported progress snapshots unchanged', function()
  local alice, _, _, interrupted = workflow_conflict()
  local original = interrupted.workflow
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local ok, _, outcome = recover_wait(alice, 'merge', 'continue')
  assert(ok); equal(outcome.workflow.status, 'complete', 'Current recovery reports completion')
  equal(original.status, 'paused', 'Previously inspected progress remains a stable snapshot')
end)
test('workflow recovery rejects a recreated operation even when its branch refs and staged resolution match', function()
  local alice = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local reviewed = alice.repository_state()
  command(a, { 'merge', '--abort' }); assert(not alice.merge('main'))
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local ok, _, result = recover_wait(git.session(a), 'merge', 'continue', { expected = reviewed })
  equal(ok, false, 'Recreated Git operation needs its own deliberate confirmation')
  equal(result.status, 'rejected', 'Stale identity is refused before Git continuation')
  equal(result.state.operation, 'merge', 'Replacement operation remains recoverable')
  equal(result.state.head, reviewed.head, 'Stale confirmation cannot create a merge commit')
end)
test('workflow recovery stops if a real Git hook changes the selected branch during continuation', function()
  local alice, feature, main = workflow_conflict()
  command(a, { 'branch', 'other', feature })
  -- Capture the new ref as part of a fresh workflow's reviewed prerequisites.
  command(a, { 'merge', '--abort' })
  assert(not alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' }))
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  vim.fn.writefile({ '#!/bin/sh', 'git switch other' }, a .. '/.git/hooks/post-commit')
  vim.fn.setfperm(a .. '/.git/hooks/post-commit', 'rwxr-xr-x')
  local ok, _, result = recover_wait(git.session(a), 'merge', 'continue')
  assert(ok); equal(result.state.branch, 'refs/heads/other', 'Actual hook change remains visible')
  equal(result.workflow.status, 'stopped', 'Changed recovery branch prevents remaining integration')
  equal(command(a, { 'rev-parse', 'main' }), main, 'Hook cannot trick resumption into integrating changed intent')
  equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Hook-triggered change never publishes')
end)
for _, choice in ipairs({ 'continue', 'abort' }) do
  test('workflow recovery does not credit an external replacement operation on ' .. choice, function()
    local alice, feature = workflow_conflict()
    command(a, { 'merge', '--abort' })
    command(a, { 'switch', '-c', 'replacement', feature .. '^' })
    vim.fn.writefile({ 'replacement' }, a .. '/file.txt'); command(a, { 'add', '.' }); command(a, { 'commit', '-m', 'Replacement branch' })
    command(a, { 'switch', 'topic' })
    assert(not alice.merge_workflow({ main_branch = 'main', feature_branch = 'topic' }))
    command(a, { 'merge', '--abort' }); assert(not alice.merge('replacement'))
    assert(alice.resolve_conflict('file.txt', { 'replacement resolution' }))
    local ok, _, result = recover_wait(git.session(a), 'merge', choice, { expected = alice.repository_state() })
    assert(ok); equal(result.state.operation, nil, 'Reviewed replacement Git operation can finish')
    local contains_main = vim.system({ 'git', '-C', a, 'merge-base', '--is-ancestor', 'main', 'topic' }):wait()
    equal(contains_main.code, 1, 'Replacement operation never integrated main')
    equal(result.workflow.completed[5], nil, 'Replacement cannot complete original interrupted integration')
    equal(result.workflow.failed, 'merge main into topic', 'Original interrupted step stays unfinished')
    equal(result.workflow.status, 'stopped', 'Original plan stops rather than claiming replacement belongs to it')
    equal(result.workflow.remaining, { 'checkout main', 'merge feature into main' }, 'Remaining integration is still explicit')
    equal(command(remote, { 'rev-parse', 'topic' }), feature, 'Replacement recovery never publishes')
  end)
end
test('workflow recovery UI reports an uninspectable index as unknown instead of clean', function()
  local alice = workflow_conflict()
  assert(alice.resolve_conflict('file.txt', { 'resolved' }))
  local plugin, ui = require('mylazygit'), require('mylazygit.ui')
  plugin.setup({ merge_workflow = { main_branch = 'main' } }); vim.api.nvim_set_current_dir(a); plugin.open()
  local original_index = vim.fn.readfile(a .. '/.git/index', 'b')
  vim.fn.writefile({ 'broken index' }, a .. '/.git/index', 'b')
  local old_select = vim.ui.select
  vim.ui.select = function(_, _, cb) cb('continue') end
  local start = #notifications
  action('gx')
  local messages = table.concat(vim.list_slice(notifications, start + 1), '\n')
  assert(messages:find('Index: unknown', 1, true), 'Failed unmerged inspection is reported as unknown')
  assert(not messages:find('Index: clean', 1, true), 'Failed inspection cannot imply a clean index')
  vim.fn.writefile(original_index, a .. '/.git/index', 'b')
  equal(alice.repository_state().operation, 'merge', 'Unknown index prevents Git continuation')
  vim.ui.select = old_select; ui.close()
end)
local ok, err = xpcall(function()
  for _, entry in ipairs(tests) do
    if not vim.env.MYLAZYGIT_TEST_FILTER or entry[1]:find(vim.env.MYLAZYGIT_TEST_FILTER, 1, true) then
    fixture()
    entry[2]()
    vim.api.nvim_set_current_dir(plugin_root)
    vim.fn.delete(root, 'rf')
    print('PASS ' .. entry[1])
    end
  end
end, debug.traceback)
vim.api.nvim_set_current_dir(plugin_root)
vim.fn.delete(root, 'rf')
if not ok then print(err); vim.cmd('cquit 1') else vim.cmd('qa!') end
