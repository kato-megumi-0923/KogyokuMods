-- 巡回与星结状态机
local M = {}

function M.init(deps)
  local run, world, runtime = deps.run, deps.world, deps.runtime
  local active_daily = deps.active_daily
  local planner, results, config = deps.planner, deps.results, deps.config
  local world_state = deps.world_state
  local call_bridge = world_state.call_bridge
  local stop_run, maybe_start_vram_reload = deps.stop_run, deps.maybe_start_vram_reload
  local WORK_REFRESH_QUERY_GAP = deps.WORK_REFRESH_QUERY_GAP
  local CLEANUP_EVERY_TPS = deps.CLEANUP_EVERY_TPS
  local VRAM_CHECK_GAP = deps.VRAM_CHECK_GAP
  local VRAM_RELOAD_COOLDOWN = deps.VRAM_RELOAD_COOLDOWN
  local CATCH_APPROACH_MAX_TRIES = deps.CATCH_APPROACH_MAX_TRIES
  local VRAM_RELOAD_BACK_RETRY = 40.0
  local VRAM_RELOAD_BACK_TIMEOUT = 80.0
  local UNCATCHABLE_WAIT_SEC = 1.8
  local UNCATCHABLE_LOW_HP_WAIT_SEC = 0.6
  local CATCH_APPROACH_DIST = 28.0
  local CATCH_DIRECT_THROW_MAX_DIST = 30.0
  local EARLY_LEAVE_CONFIRM_SEC = 2.0
  local WORK_CLEARED_LEAVE_SEC = 1.0
  local EARLY_LEAVE_MIN_SCANS = 2
  local NEARBY_RETRY_COOLDOWN = 30.0
  local REVIVE_HEAL_TIMEOUT = 12.0
  local REVIVE_OUT_SETTLE = 1.5
  local REVIVE_BACK_RETRY = 12.0
  local REVIVE_BACK_TIMEOUT = 30.0
  local REVIVE_BACK_SETTLE = 1.5
  local BOSS_DIFF_REQ_TIMEOUT = 12.0
  local BOSS_DIFF_SETTLE_SEC = 2.5
  local BOSS_DIFF_OUT_TIMEOUT = 25.0
  local BOSS_DIFF_OUT_SETTLE = 1.5
  local BOSS_DIFF_BACK_RETRY = 15.0
  local BOSS_DIFF_BACK_TIMEOUT = 40.0
  local BOSS_DIFF_BACK_SETTLE = 2.0

  local function parse_world_diff_info(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local cur_s, max_s = raw:match("^(%d+)|(%d+)$")
    local cur_lv, max_lv = tonumber(cur_s) or 0, tonumber(max_s) or 0
    if cur_lv <= 0 or max_lv <= 0 then return nil end
    return cur_lv, max_lv
  end

  local function parse_world_diff_poll(raw)
    if type(raw) ~= "string" or raw == "" then return "pending", 0, 0 end
    local kind, a, b = raw:match("^([^|]+)|([^|]*)|?(.*)$")
    if kind == "done" then return "done", tonumber(a) or 0, 0 end
    if kind == "error" then return "error", tonumber(a) or -1, tonumber(b) or 0 end
    if kind == "syncing" then return "syncing", tonumber(a) or 0, 0 end
    return "pending", tonumber(a) or 0, 0
  end

  local function finish_boss_diff(g, ctx, sw, ok, err_reason)
    pcall(call_bridge, g, "world_diff_clear()")
    run.boss_diff = nil
    run.boss_diff_checked = run.boss_diff_checked or {}
    if sw and sw.origin_world and sw.origin_world > 0 then
      run.boss_diff_checked[sw.origin_world] = true
    end
    local wname = config.world_display_name(sw and sw.origin_world or world.id)
    if ok then
      run.note = string.format("%s已切至最高世界等级 Lv.%d，继续首领巡回", wname, sw.target_lv)
      if ctx and ctx.log then
        ctx.log(string.format("首领难度切换 · %s(%d) 已切至最高已解锁世界等级 Lv.%d（原 Lv.%d）",
          wname, sw.origin_world, sw.target_lv, sw.from_lv))
      end
    else
      run.note = string.format("%s切最高世界等级失败，按原等级 Lv.%d 继续巡回", wname, sw.from_lv)
      if ctx and ctx.log then
        ctx.log(string.format("首领难度切换 · %s(%d) 切换 Lv.%d→Lv.%d 失败(%s)，已按原等级继续",
          wname, sw.origin_world, sw.from_lv, sw.target_lv, tostring(err_reason or "unknown")))
      end
    end
    run.phase = (sw and sw.resume_phase) or "travel"
  end

  local function start_boss_diff_transit_out(g, ctx, sw, reason_text)
    local raw_city = call_bridge(g, string.format("pick_reload_city(%d)", sw.origin_world))
    local transit_wid = math.floor(tonumber(raw_city) or 0)
    if transit_wid <= 0 or transit_wid == sw.origin_world then
      return false
    end
    local tr = call_bridge(g, string.format("transfer_map(%d)", transit_wid))
    if tr ~= "ok" then
      if ctx and ctx.log then
        ctx.log(string.format("首领难度切换 · 传往%s(%d)脱战失败(%s)",
          config.world_display_name(transit_wid), transit_wid, tostring(tr or "nil")))
      end
      return false
    end
    sw.used_transit = true
    sw.transit_world = transit_wid
    sw.stage = "transit_out"
    sw.stage_since = runtime.elapsed
    sw.arrived_at = 0
    run.note = string.format("战斗中，前往%s脱战后切至最高世界等级 Lv.%d…",
      config.world_display_name(transit_wid), sw.target_lv)
    if ctx and ctx.log then
      ctx.log(string.format("首领难度切换 · %s，正在传往%s(%d)脱战后再切%s(%d)至 Lv.%d",
        reason_text or "当前处于战斗中",
        config.world_display_name(transit_wid), transit_wid,
        config.world_display_name(sw.origin_world), sw.origin_world, sw.target_lv))
    end
    return true
  end

  local function start_boss_diff_transit_back(g, ctx, sw)
    local tr = call_bridge(g, string.format("transfer_map(%d)", sw.origin_world))
    sw.stage = "transit_back"
    sw.stage_since = runtime.elapsed
    sw.back_arrived_at = 0
    sw.retried_back = false
    if tr ~= "ok" and ctx and ctx.log then
      ctx.log(string.format("首领难度切换 · 返回%s(%d)初次请求失败(%s)，将自动重试",
        config.world_display_name(sw.origin_world), sw.origin_world, tostring(tr or "nil")))
    end
    run.note = sw.failed
      and string.format("切最高等级失败，正在返回%s继续巡回…", config.world_display_name(sw.origin_world))
      or string.format("已切至最高世界等级 Lv.%d，正在返回%s…", sw.target_lv, config.world_display_name(sw.origin_world))
  end

  local function maybe_start_boss_max_diff(g, ctx, opts)
    if not opts or opts.boss_max_diff == false then return false end
    if not world_state.has_boss_in_run(run.mode, opts) then return false end
    if run.boss_diff then return false end
    if not world.valid or world.loading then return false end
    local wid = world.id or 0
    if wid ~= 100 and wid ~= 101 then return false end
    run.boss_diff_checked = run.boss_diff_checked or {}
    if run.boss_diff_checked[wid] then return false end

    local raw = call_bridge(g, string.format("world_diff_info(%d)", wid))
    local cur_lv, max_lv = parse_world_diff_info(raw)
    if not cur_lv or not max_lv then
      -- 桥接未返回有效难度信息时本次标记已检查，避免每帧重复查询
      run.boss_diff_checked[wid] = true
      return false
    end
    if cur_lv >= max_lv then
      run.boss_diff_checked[wid] = true
      if ctx and ctx.log then
        ctx.log(string.format("首领难度检查 · %s(%d) 已处于最高已解锁世界等级 Lv.%d",
          config.world_display_name(wid), wid, cur_lv))
      end
      return false
    end

    run.boss_diff = {
      origin_world = wid,
      from_lv = cur_lv,
      target_lv = max_lv,
      resume_phase = "travel",
      stage = "check_battle",
      stage_since = runtime.elapsed,
      used_transit = false,
      transit_world = 0,
      arrived_at = 0,
      back_arrived_at = 0,
      retried_back = false,
      failed = false,
      fail_reason = "",
    }
    run.phase = "boss_diff"
    run.note = string.format("正在将%s世界等级由 Lv.%d 切至最高档 Lv.%d…",
      config.world_display_name(wid), cur_lv, max_lv)
    if ctx and ctx.log then
      ctx.log(string.format("首领难度切换 · %s(%d) 当前世界等级 Lv.%d < 最高已解锁 Lv.%d，自动切换至最高档",
        config.world_display_name(wid), wid, cur_lv, max_lv))
    end
    return true
  end

  local function step_boss_diff(g, ctx, opts)
    local sw = run.boss_diff
    if not sw then
      run.phase = "travel"
      return
    end
    local now = runtime.elapsed

    if sw.stage == "check_battle" then
      local cur_lv = parse_world_diff_info(call_bridge(g, string.format("world_diff_info(%d)", sw.origin_world)))
      if cur_lv and cur_lv == sw.target_lv then
        finish_boss_diff(g, ctx, sw, true)
        return
      end
      local raw_b = tostring(call_bridge(g, "is_in_battle()") or "")
      local in_b, reason = raw_b:match("^([01])|(.*)$")
      if in_b == "1" and not sw.used_transit then
        if start_boss_diff_transit_out(g, ctx, sw, "检测到战斗中(" .. (reason ~= "" and reason or "combat") .. ")") then
          return
        end
      end
      sw.stage = "request"
      sw.stage_since = now
    end

    if sw.stage == "transit_out" then
      if world.id == sw.transit_world and world.valid and not world.loading then
        if sw.arrived_at <= 0 then
          sw.arrived_at = now
        end
        if (now - sw.arrived_at) < BOSS_DIFF_OUT_SETTLE then
          run.note = string.format("已抵达%s脱战，准备切至最高世界等级 Lv.%d…",
            config.world_display_name(sw.transit_world), sw.target_lv)
          return
        end
        sw.stage = "request"
        sw.stage_since = now
      elseif (now - sw.stage_since) >= BOSS_DIFF_OUT_TIMEOUT then
        finish_boss_diff(g, ctx, sw, false, "transit_out_timeout")
        return
      else
        run.note = string.format("正在前往%s脱战以切换世界等级…", config.world_display_name(sw.transit_world))
        return
      end
    end

    if sw.stage == "request" then
      local res = call_bridge(g, string.format("world_diff_req(%d,%d)", sw.origin_world, sw.target_lv))
      if res ~= "ok" then
        if sw.used_transit and world.id ~= sw.origin_world then
          sw.failed = true
          sw.fail_reason = tostring(res or "req_failed")
          start_boss_diff_transit_back(g, ctx, sw)
        else
          finish_boss_diff(g, ctx, sw, false, tostring(res or "req_failed"))
        end
        return
      end
      sw.stage = "wait_rsp"
      sw.stage_since = now
      run.note = string.format("正在切换%s世界等级至最高档 Lv.%d…",
        config.world_display_name(sw.origin_world), sw.target_lv)
      return
    end

    if sw.stage == "wait_rsp" then
      local pstate, pval = parse_world_diff_poll(call_bridge(g, string.format("world_diff_poll(%d,%d)", sw.origin_world, sw.target_lv)))
      if pstate == "done" then
        pcall(call_bridge, g, "world_diff_clear()")
        if sw.used_transit and world.id ~= sw.origin_world then
          start_boss_diff_transit_back(g, ctx, sw)
        else
          sw.stage = "settle"
          sw.stage_since = now
          run.note = string.format("已切换至最高世界等级 Lv.%d，等待首领刷新…", sw.target_lv)
        end
        return
      elseif pstate == "error" or (now - sw.stage_since) >= BOSS_DIFF_REQ_TIMEOUT then
        local err_tag = pstate == "error" and ("err=" .. tostring(pval)) or "timeout"
        pcall(call_bridge, g, "world_diff_clear()")
        if not sw.used_transit and pstate == "error" then
          if start_boss_diff_transit_out(g, ctx, sw, "原地切难度被拒绝(" .. err_tag .. ")") then
            return
          end
        end
        if sw.used_transit and world.id ~= sw.origin_world then
          sw.failed = true
          sw.fail_reason = err_tag
          start_boss_diff_transit_back(g, ctx, sw)
        else
          finish_boss_diff(g, ctx, sw, false, err_tag)
        end
        return
      end
      run.note = string.format("正在等待%s世界等级切换至 Lv.%d…",
        config.world_display_name(sw.origin_world), sw.target_lv)
      return
    end

    if sw.stage == "settle" then
      if (now - sw.stage_since) < BOSS_DIFF_SETTLE_SEC then
        run.note = string.format("已切换至最高世界等级 Lv.%d，等待首领刷新…", sw.target_lv)
        return
      end
      finish_boss_diff(g, ctx, sw, true)
      return
    end

    if sw.stage == "transit_back" then
      if world.id == sw.origin_world and world.valid and not world.loading then
        if sw.back_arrived_at <= 0 then
          sw.back_arrived_at = now
        end
        if (now - sw.back_arrived_at) < BOSS_DIFF_BACK_SETTLE then
          run.note = string.format("已返回%s，等待场景稳定…", config.world_display_name(sw.origin_world))
          return
        end
        finish_boss_diff(g, ctx, sw, not sw.failed, sw.fail_reason)
        return
      end
      local elapsed_back = now - sw.stage_since
      if not sw.retried_back and elapsed_back >= BOSS_DIFF_BACK_RETRY and world.valid and not world.loading then
        sw.retried_back = true
        if ctx and ctx.log then
          ctx.log(string.format("首领难度切换 · 返回%s(%d)等待较久，重试传送",
            config.world_display_name(sw.origin_world), sw.origin_world))
        end
        pcall(call_bridge, g, string.format("transfer_map(%d)", sw.origin_world))
      elseif elapsed_back >= BOSS_DIFF_BACK_TIMEOUT then
        stop_run(g, string.format("切世界等级后返回%s超时，已自动停止",
          config.world_display_name(sw.origin_world)), opts.keep_one_hp, ctx)
      end
      return
    end
  end

  -- ---- 巡回主状态机 ----
  local function step_run(g, ctx, opts)
    if not run.active then return end
    if opts.catch_limit > 0 and run.caught >= opts.catch_limit then
      stop_run(g, string.format("已达捕捉上限(%d只)，自动停止", run.caught), opts.keep_one_hp, ctx)
      return
    end

    -- 队伍阵亡自动回主城复活：阶段 1 切往主城/复活点并确认全队复活
    if run.phase == "revive_out" then
      local rv = run.revive
      if not rv then run.phase = "travel"; return end
      local arrived = false
      if rv.same_map then
        arrived = world.valid and not world.loading and (runtime.elapsed - rv.started) >= 1.5
      else
        arrived = world.id == rv.revive_world and world.valid and not world.loading
      end
      if arrived then
        if rv.arrived_at == 0 then
          rv.arrived_at = runtime.elapsed
          run.note = string.format("已抵达%s，等待全队复活回血…", config.world_display_name(rv.revive_world))
        end
        local h = world_state.read_party_health(g)
        if h.known and h.dead == 0 and h.alive > 0 then
          if (runtime.elapsed - rv.arrived_at) < REVIVE_OUT_SETTLE then
            run.note = string.format("全队已在%s复活，准备返回%s…",
              config.world_display_name(rv.revive_world), config.world_display_name(rv.origin_world))
            return
          end
          if rv.same_map then
            world_state.finish_party_revive(g, ctx, rv)
            return
          end
          local back_res = call_bridge(g, string.format("transfer_map(%d)", rv.origin_world))
          if back_res == "ok" then
            run.phase = "revive_back"
            rv.arrived_at = 0
            rv.back_started = runtime.elapsed
            rv.deadline = runtime.elapsed + REVIVE_BACK_TIMEOUT
            rv.retried_back = false
            run.note = string.format("全队已复活，正在返回%s继续巡回…", config.world_display_name(rv.origin_world))
            ctx.log(string.format("队伍自动复活 · 全队已在%s复活，正在返回%s(%d)",
              config.world_display_name(rv.revive_world), config.world_display_name(rv.origin_world), rv.origin_world))
          elseif runtime.elapsed >= rv.deadline then
            stop_run(g, "回主城复活后返回原地图失败：" .. tostring(back_res), opts.keep_one_hp, ctx)
          end
          return
        end
        if (runtime.elapsed - rv.arrived_at) >= REVIVE_HEAL_TIMEOUT then
          stop_run(g, string.format("在%s等待复活超时（仍有角色阵亡），已自动停止",
            config.world_display_name(rv.revive_world)), opts.keep_one_hp, ctx)
        end
        return
      end
      if runtime.elapsed >= rv.deadline then
        stop_run(g, string.format("前往%s复活超时，已自动停止", config.world_display_name(rv.revive_world)), opts.keep_one_hp, ctx)
      end
      return
    end

    -- 队伍阵亡自动回主城复活：阶段 2 返回原地图并恢复当前站点/模式
    if run.phase == "revive_back" then
      local rv = run.revive
      if not rv then run.phase = "travel"; return end
      if world.id == rv.origin_world and world.valid and not world.loading then
        if rv.arrived_at == 0 then
          rv.arrived_at = runtime.elapsed
          run.note = string.format("已返回%s，等待场景稳定…", config.world_display_name(rv.origin_world))
        end
        if (runtime.elapsed - rv.arrived_at) < REVIVE_BACK_SETTLE then return end
        world_state.finish_party_revive(g, ctx, rv)
        return
      end
      local back_elapsed = runtime.elapsed - (rv.back_started or rv.started or runtime.elapsed)
      if not rv.retried_back and back_elapsed >= REVIVE_BACK_RETRY and world.valid and not world.loading then
        rv.retried_back = true
        ctx.log(string.format("队伍自动复活 · 返回原地图(%d)等待较久，重试一次跨图请求", rv.origin_world))
        pcall(call_bridge, g, string.format("transfer_map(%d)", rv.origin_world))
      elseif runtime.elapsed >= rv.deadline then
        stop_run(g, string.format("复活后返回%s超时，已自动停止", config.world_display_name(rv.origin_world)), opts.keep_one_hp, ctx)
      end
      return
    end

    -- 高显存跨图清缓存：阶段 1 切往中转大世界
    if run.phase == "reload_out" then
      local rl = run.reload
      if not rl then run.phase = "travel"; return end
      if world.id == rl.transit_world and world.valid and not world.loading then
        if rl.arrived_at == 0 then
          rl.arrived_at = runtime.elapsed
          pcall(call_bridge, g, "cleanup_assets(true)")
          run.note = string.format("已切入%s释放缓存，即将返回%s…",
            config.world_display_name(rl.transit_world), config.world_display_name(rl.origin_world))
        end
        if (runtime.elapsed - rl.arrived_at) < 2.5 then return end
        local back_res = call_bridge(g, string.format("transfer_map(%d)", rl.origin_world))
        if back_res == "ok" then
          run.phase = "reload_back"
          rl.arrived_at = 0
          rl.back_started = runtime.elapsed
          rl.deadline = runtime.elapsed + VRAM_RELOAD_BACK_TIMEOUT
          run.note = string.format("缓存已释放，正在返回%s继续巡回…", config.world_display_name(rl.origin_world))
        elseif runtime.elapsed >= rl.deadline then
          stop_run(g, "跨图清显存后返回原地图失败：" .. tostring(back_res), opts.keep_one_hp, ctx)
        end
        return
      end
      if runtime.elapsed >= rl.deadline then
        -- 未切出原地图时直接放弃本次清理并恢复原巡回进度，避免卡死
        runtime.last_map_reload_at = runtime.elapsed - VRAM_RELOAD_COOLDOWN + 180.0
        local resume = rl.resume_phase or "travel"
        run.reload = nil
        run.phase = resume
        run.note = "跨图清理超时，已恢复当前地图巡回"
        ctx.log("显存自动回收 · 切往中转大世界超时，已恢复原地图继续巡回（3 分钟后重试）")
      end
      return
    end

    -- 高显存跨图清缓存：阶段 2 返回原大世界并无缝续刷
    if run.phase == "reload_back" then
      local rl = run.reload
      if not rl then run.phase = "travel"; return end
      if world.id == rl.origin_world and world.valid and not world.loading then
        if rl.arrived_at == 0 then
          rl.arrived_at = runtime.elapsed
          run.note = string.format("已返回%s，准备继续第 %d 轮站点 %d/%d…",
            config.world_display_name(rl.origin_world), run.pass_done + 1, math.max(1, run.stop_idx), #run.route)
        end
        if (runtime.elapsed - rl.arrived_at) < 2.0 then return end
        local after = world_state.read_memory_stats(g)
        local after_mb = after and after.gfx_mb or 0
        local freed_mb = math.max(0, rl.before_mb - after_mb)
        local label = world_state.format_mem_source(after and after.source or rl.source)
        if after_mb > 0 then
          runtime.vram_baseline_mb = after_mb
        end
        runtime.vram_baseline_ready_at = runtime.elapsed + 6.0
        runtime.last_map_reload_at = runtime.elapsed
        runtime.next_vram_check = runtime.elapsed + VRAM_CHECK_GAP
        runtime.tp_since_cleanup = 0
        runtime.tps_since_reload = 0
        local resume = rl.resume_phase or "travel"
        run.reload = nil
        run.phase = resume
        run.note = string.format("缓存清理完成（%s %.1f→%.1fGB），继续巡回",
          label, rl.before_mb / 1024.0, after_mb / 1024.0)
        ctx.log(string.format("显存自动回收 · 跨图重载完成 地图=%d↔%d %s=%.0fMB→%.0fMB（释放%.0fMB） 继续第%d/%d轮 站点%d/%d",
          rl.origin_world, rl.transit_world, label, rl.before_mb, after_mb, freed_mb,
          run.pass_done + 1, run.max_passes, math.max(1, run.stop_idx), #run.route))
        return
      end
      local back_elapsed = runtime.elapsed - (rl.back_started or rl.started or runtime.elapsed)
      if not rl.retried_back and back_elapsed >= VRAM_RELOAD_BACK_RETRY and world.valid and not world.loading then
        rl.retried_back = true
        ctx.log(string.format("显存自动回收 · 返回原地图(%d)等待较久，重试一次跨图请求", rl.origin_world))
        pcall(call_bridge, g, string.format("transfer_map(%d)", rl.origin_world))
      elseif runtime.elapsed >= rl.deadline then
        stop_run(g, "跨图清显存返回原地图超时，已自动停止", opts.keep_one_hp, ctx)
      end
      return
    end

    -- 首领巡回开刷前：将当前大世界地图自动切至最高已解锁世界等级
    if run.phase == "boss_diff" then
      step_boss_diff(g, ctx, opts)
      return
    end

    -- 全模式队伍存活守卫：任意角色阵亡即立刻前往主城复活后再返回继续（覆盖附近/补图鉴/全图/首领巡回/工作奇波）
    if world_state.maybe_start_party_revive(g, ctx, opts) then
      return
    end

    -- 轮间等待野怪刷新（首领巡回按首领 1 分钟实机刷新节奏轮询；其他模式按普通野怪刷新周期倒计时）
    if run.phase == "respawn_wait" then
      if world.loading or not world.valid then return end
      -- 工作奇波：不按时间倒计时，定时查询当前地图工作点位的服务器刷新状态，只去已刷新的点位
      if run.mode == "work" then
        if runtime.elapsed < (run.work_refresh_next or 0) then return end
        run.work_refresh_next = runtime.elapsed + WORK_REFRESH_QUERY_GAP
        opts.work_player_lv = world.player_lv or 0
        local anchor = run.map_first_stop[world.id]
        local bx, by, bz = world.x, world.y, world.z
        if anchor then bx, by, bz = anchor.x, anchor.y, anchor.z end
        local live_boss = call_bridge(g, "boss_live_points()") or ""
        local all_route = planner.build_route(world.id, "work", bx, by, bz, opts, live_boss)
        if #all_route == 0 then
          stop_run(g, config.format_no_route_note(opts, false), opts.keep_one_hp, ctx)
          return
        end
        local ready = world_state.query_work_ready(g, world.id, all_route)
        local ready_route = planner.filter_work_route(all_route, ready)
        local total = #all_route
        local pass_total = math.max(1, run.max_passes or 1)
        if #ready_route > 0 then
          local boss_only_filler = (active_daily.id == "") and world_state.route_has_non_boss(all_route) and (not world_state.route_has_non_boss(ready_route))
          run.boss_filler_active = boss_only_filler
          run.route = ready_route
          run.target_tries = {}
          run.press_tries = {}
          run.press_zero_streak = {}
          run.press_started = {}
          run.press_last_hp = {}
          run.press_last_progress = {}
          run.killed_uuids = {}
          run.stop_idx = 1
          run.phase = "travel"
          if boss_only_filler then
            run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #ready_route)
            ctx.log(string.format("工作奇波轮间插空 · 地图=%d 仅首领刷新（%d/%d），顺手抓捕（不计入轮数，已完成 %d/%d 轮）",
              world.id, #ready_route, total, run.pass_done, pass_total))
          else
            local next_pass = math.min(run.pass_done + 1, pass_total)
            ctx.log(string.format("工作奇波刷新查询 · 地图=%d 已刷新 %d/%d 个点位，开始第 %d/%d 轮",
              world.id, #ready_route, total, next_pass, pass_total))
            run.note = ""
            world_state.begin_map_round(world.id, run.route)
          end
          return
        end
        run.route = all_route
        run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", total, WORK_REFRESH_QUERY_GAP)
        return
      end
      if world_state.is_boss_clear_tour(run.mode, opts) then
        local remain = math.max(0, (run.boss_wait_target_t or runtime.elapsed) - runtime.elapsed)
        if run.boss_summary then
          run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
            world_state.format_countdown(remain), run.boss_summary.total_bosses_left or 0, run.boss_summary.total_remain or 0)
        else
          run.note = string.format("等待首领刷新（约剩 %s）", world_state.format_countdown(remain))
        end
        if runtime.elapsed < (run.boss_wait_poll_at or 0) then return end
        run.boss_wait_poll_at = runtime.elapsed + 5.0
        local live_boss = call_bridge(g, "boss_live_points()") or ""
        local summary = planner.boss_route_summary(world.id, opts, live_boss)
        run.boss_summary = summary
        local anchor = run.map_first_stop[world.id]
        local sx, sy, sz = world.x, world.y, world.z
        if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
        local new_route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss)
        if #new_route > 0 then
          ctx.log(string.format("首领刷新就绪 · 地图=%d 可刷站点=%d 本图余=%d只/%d次 开始第 %d 轮",
            world.id, #new_route, summary.total_bosses_left, summary.total_remain, run.pass_done + 1))
          run.route = new_route
          run.target_tries = {}
          run.press_tries = {}
          run.press_zero_streak = {}
          run.press_started = {}
          run.press_last_hp = {}
          run.press_last_progress = {}
          run.kill_tries = {}
          run.kill_zero_streak = {}
          run.kill_started = {}
          run.kill_last_hp = {}
          run.kill_last_progress = {}
          run.killed_uuids = {}
          run.stop_idx = 1
          run.phase = "travel"
          run.note = ""
          world_state.begin_map_round(world.id, run.route)
          return
        end
        if summary.cooling_count > 0 and runtime.elapsed < (run.boss_wait_deadline or 0) then
          if summary.min_cooldown and summary.min_cooldown > 0 then
            run.boss_wait_target_t = runtime.elapsed + summary.min_cooldown
            local want_dl = runtime.elapsed + math.max(95, summary.min_cooldown + 40)
            if want_dl > (run.boss_wait_deadline or 0) then
              run.boss_wait_deadline = want_dl
            end
          end
          return
        end
        -- 本图首领今日次数已清完（或等待超时未刷出）
        if summary.cooling_count == 0 then
          run.boss_worlds_done[world.id] = true
        end
        if opts.dual_map and (world.id == 100 or world.id == 101) then
          local next_city = (world.id == 100) and 101 or 100
          if not run.boss_worlds_done[next_city] then
            local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
            if tr == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = next_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = runtime.elapsed + 45.0
              run.wait_until = runtime.elapsed + 2.0
              run.boss_last_switch_at = runtime.elapsed
              run.note = string.format("%s目标首领暂无可刷，正在切换至%s…",
                config.world_display_name(world.id), config.world_display_name(next_city))
              return
            end
          end
        end
        stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
        return
      end
      local wait_sec = opts.respawn_wait_sec or 0
      local target_t = (run.respawn_base or runtime.elapsed) + wait_sec
      local remain = target_t - runtime.elapsed
      local unlimited_pass = world_state.is_dex_only_tour(run.mode, opts)
      local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
      local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
      local need_dex_wait = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
      if remain > 0 then
        -- 等待普通野怪刷新期间，每隔 5 秒检查链路中今日未满 5 次且已刷新的首领，优先插空清掉
        if remain >= 15 and runtime.elapsed >= (run.filler_poll_at or 0) then
          run.filler_poll_at = runtime.elapsed + 5.0
          local live_boss = call_bridge(g, "boss_live_points()") or ""
          local dex_incomplete = need_dex_wait and world_state.query_dex_incomplete(g) or ""
          opts.work_player_lv = world.player_lv or 0
          local boss_stops = planner.build_boss_subroute(world.id, run.mode, world.x, world.y, world.z, opts, live_boss, dex_incomplete)
          if #boss_stops > 0 then
            run.boss_filler_active = true
            run.route = boss_stops
            run.target_tries = {}
            run.press_tries = {}
            run.press_zero_streak = {}
            run.press_started = {}
            run.press_last_hp = {}
            run.press_last_progress = {}
            run.killed_uuids = {}
            run.stop_idx = 1
            run.phase = "travel"
            run.note = string.format("轮间插空清首领（%d 只）· 野怪剩 %s", #boss_stops, world_state.format_countdown(remain))
            ctx.log(string.format("轮间清首领 · 距%s野怪刷新剩 %s，检测到 %d 只可刷首领，优先插空清理",
              pass_tag, world_state.format_countdown(remain), #boss_stops))
            return
          end
        end
        run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", world_state.format_countdown(remain), pass_tag)
        return
      end
      ctx.log(string.format("巡回等待刷新 · 倒计时结束，开始%s 地图=%d", pass_tag, world.id))
      local live_boss = call_bridge(g, "boss_live_points()") or ""
      local dex_incomplete = need_dex_wait and world_state.query_dex_incomplete(g) or ""
      local has_dex_data = false
      if need_dex_wait then has_dex_data = planner.parse_dex_incomplete(dex_incomplete) end
      opts.work_player_lv = world.player_lv or 0
      local anchor = run.map_first_stop[world.id]
      local sx, sy, sz = world.x, world.y, world.z
      if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
      run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
      if #run.route == 0 then
        if world_state.is_dex_only_tour(run.mode, opts) and has_dex_data then
          stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
        else
          stop_run(g, "刷新等待结束后当前地图未找到匹配点位", opts.keep_one_hp, ctx)
        end
        return
      end
      run.target_tries = {}
      run.press_tries = {}
      run.press_zero_streak = {}
      run.press_started = {}
      run.press_last_hp = {}
      run.press_last_progress = {}
      run.killed_uuids = {}
      run.stop_idx = 1
      run.phase = "travel"
      run.note = ""
      world_state.begin_map_round(world.id, run.route)
      return
    end

    -- 跨图加载等待
    if run.phase == "map_wait" then
      if world.loading or not world.valid then return end
      local target_wid = run.map_wait_target or 0
      if target_wid > 0 then
        if world.id ~= target_wid then
          if (run.map_wait_deadline or 0) > 0 and runtime.elapsed >= run.map_wait_deadline then
            stop_run(g, string.format("自动传送至%s超时，请手动切换地图后重试", config.world_display_name(target_wid)),
              opts.keep_one_hp, ctx)
          end
          return
        end
        if (run.map_wait_arrived or 0) <= 0 then
          run.map_wait_arrived = runtime.elapsed
          run.note = string.format("已抵达%s，等待场景稳定…", config.world_display_name(target_wid))
          return
        end
        if runtime.elapsed - run.map_wait_arrived < 2.0 then return end
        run.map_wait_target = 0
        run.map_wait_arrived = 0
        run.map_wait_deadline = 0
      elseif runtime.elapsed < run.wait_until then
        return
      end
      if run.mode ~= "work" and not world_state.is_boss_clear_tour(run.mode, opts) then
        local wait_sec = opts.respawn_wait_sec or 0
        local prev_start = run.map_round_started[world.id]
        if prev_start and wait_sec > 0 and (prev_start + wait_sec) > runtime.elapsed then
          local remain = (prev_start + wait_sec) - runtime.elapsed
          local unlimited_pass = world_state.is_dex_only_tour(run.mode, opts)
          local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
          local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
          run.respawn_base = prev_start
          run.phase = "respawn_wait"
          run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", world_state.format_countdown(remain), pass_tag)
          ctx.log(string.format("巡回等待刷新 · 跨图切回地图=%d 距上次开刷=%.0fs 需等待=%s 准备%s",
            world.id, runtime.elapsed - prev_start, world_state.format_countdown(remain), pass_tag))
          return
        end
      end
      local live_boss = call_bridge(g, "boss_live_points()") or ""
      local need_dex_map = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
      local dex_incomplete = need_dex_map and world_state.query_dex_incomplete(g) or ""
      local has_dex_data = false
      if need_dex_map then has_dex_data = planner.parse_dex_incomplete(dex_incomplete) end
      opts.work_player_lv = world.player_lv or 0
      local anchor = run.map_first_stop[world.id]
      local sx, sy, sz = world.x, world.y, world.z
      if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
      run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
      if #run.route == 0 then
        if world_state.is_dex_only_tour(run.mode, opts) and has_dex_data then
          stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
          return
        end
        if world_state.is_boss_clear_tour(run.mode, opts) then
          local summary = planner.boss_route_summary(world.id, opts, live_boss)
          run.boss_summary = summary
          if summary.cooling_count > 0 then
            local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
            run.phase = "respawn_wait"
            run.boss_wait_target_t = runtime.elapsed + cd
            run.boss_wait_poll_at = runtime.elapsed + 5.0
            run.boss_wait_deadline = runtime.elapsed + math.max(95, cd + 40)
            run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
              world_state.format_countdown(cd), summary.total_bosses_left, summary.total_remain)
            return
          end
          run.boss_worlds_done[world.id] = true
          -- 若另一张图还没清完且开了双图轮替，允许切回去继续清冷却中的首领
          if opts.dual_map and (world.id == 100 or world.id == 101) then
            local other_city = (world.id == 100) and 101 or 100
            if not run.boss_worlds_done[other_city] and (runtime.elapsed - (run.boss_last_switch_at or 0)) >= 20.0 then
              local tr = call_bridge(g, string.format("transfer_map(%d)", other_city))
              if tr == "ok" then
                run.phase = "map_wait"
                run.map_wait_target = other_city
                run.map_wait_arrived = 0
                run.map_wait_deadline = runtime.elapsed + 45.0
                run.wait_until = runtime.elapsed + 2.0
                run.boss_last_switch_at = runtime.elapsed
                run.note = string.format("%s目标首领次数已清完，返回%s继续清次…",
                  config.world_display_name(world.id), config.world_display_name(other_city))
                return
              end
            end
          end
          stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
          return
        end
        stop_run(g, config.format_no_route_note(opts, true), opts.keep_one_hp, ctx)
        return
      end
      run.target_tries = {}
      run.press_tries = {}
      run.press_zero_streak = {}
      run.press_started = {}
      run.press_last_hp = {}
      run.press_last_progress = {}
      run.kill_tries = {}
      run.kill_zero_streak = {}
      run.kill_started = {}
      run.kill_last_hp = {}
      run.kill_last_progress = {}
      run.killed_uuids = {}
      if run.mode == "work" then
        local all_route_m = run.route
        local all_count = #all_route_m
        local ready = world_state.query_work_ready(g, world.id, all_route_m)
        local ready_route = planner.filter_work_route(all_route_m, ready)
        if #ready_route == 0 then
          run.boss_filler_active = false
          run.phase = "respawn_wait"
          run.work_refresh_next = runtime.elapsed + WORK_REFRESH_QUERY_GAP
          run.note = string.format("等待工作奇波刷新（已刷新 0/%d）· 每 %d 秒查询", all_count, WORK_REFRESH_QUERY_GAP)
          ctx.log(string.format("工作奇波刷新查询 · 地图=%d 当前无已刷新点位（0/%d），进入等待查询", world.id, all_count))
          return
        end
        local boss_only_filler = (active_daily.id == "") and world_state.route_has_non_boss(all_route_m) and (not world_state.route_has_non_boss(ready_route))
        run.boss_filler_active = boss_only_filler
        run.route = ready_route
        local pass_total = math.max(1, run.max_passes or 1)
        if boss_only_filler then
          ctx.log(string.format("工作奇波轮间插空 · 地图=%d 切图后仅首领刷新（%d/%d），先顺手抓捕（不计入轮数）",
            world.id, #ready_route, all_count))
        else
          ctx.log(string.format("工作奇波刷新查询 · 地图=%d 已刷新 %d/%d 个点位，开始第 %d/%d 轮",
            world.id, #ready_route, all_count, math.min(run.pass_done + 1, pass_total), pass_total))
        end
      end
      run.stop_idx = 1
      run.phase = "travel"
      if not run.boss_filler_active then
        world_state.begin_map_round(world.id, run.route)
      else
        run.note = string.format("轮间插空首领（%d 只）· 等待普通工作奇波刷新", #run.route)
      end
      return
    end

    -- 传送到下一个点位
    if run.phase == "travel" then
      -- 刷首领前（含跨图切入另一大世界后）优先自动切至当前大世界最高已解锁世界等级
      if maybe_start_boss_max_diff(g, ctx, opts) then
        return
      end
      -- 工作奇波：发起传送前实时复查目标站点全部 map_ids 的服务器状态，
      -- 仅当该站所有成员点位均明确返回 state==0（已在邻近站点顺手清空）时才跳过，避免白跑传送或漏掉同站其他未清点位。
      if run.mode == "work" then
        while run.route[run.stop_idx] do
          local cand = run.route[run.stop_idx]
          local mids = planner.node_map_ids(cand)
          if #mids == 0 then break end
          local id_strs = {}
          for i = 1, #mids do id_strs[i] = tostring(mids[i]) end
          local raw_st = call_bridge(g, string.format("work_live_points(%d,%q)", world.id, table.concat(id_strs, ",")))
          local state_map = {}
          if type(raw_st) == "string" then
            for id_s, st_s in raw_st:gmatch("(%d+):(%-?%d+)") do
              local id_n = tonumber(id_s)
              if id_n then state_map[id_n] = tonumber(st_s) end
            end
          end
          local all_zero = true
          for _, mid in ipairs(mids) do
            if state_map[mid] ~= 0 then
              all_zero = false
              break
            end
          end
          if all_zero then
            ctx.log(string.format("工作奇波 · 跳过已清空点位 站点=%d/%d %s（map_ids=%s，已在邻近站点顺手清理）",
              run.stop_idx, #run.route, cand.name or "", table.concat(id_strs, ",")))
            run.stop_idx = run.stop_idx + 1
          else
            break
          end
        end
      end
      local stop = run.route[run.stop_idx]
      if not stop then
        -- 轮间插空清首领结束：不计入正式轮数，也不重置野怪冷却基准；剩余等待足够时撤回安全传送点继续等下一波首领或正式开轮
        if run.boss_filler_active then
          run.boss_filler_active = false
          if run.mode == "work" then
            if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
              run.work_refresh_next = runtime.elapsed + 5.0
              return
            end
            if runtime.tp_since_cleanup > 0 then
              world_state.maybe_cleanup_assets(g, ctx, true)
            end
            local retreated = false
            if world.id > 0 then
              local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
              if rtr == "ok" then
                retreated = true
                runtime.tp_recover_until = runtime.elapsed + 35.0
                ctx.log(string.format("工作奇波轮间插空 · 地图=%d 本波首领已抓完，撤回安全传送点继续等待普通点位刷新（已完成 %d/%d 轮）",
                  world.id, run.pass_done, math.max(1, run.max_passes or 1)))
              else
                ctx.log(string.format("工作奇波轮间插空 · 地图=%d 本波首领已抓完，继续等待普通点位刷新（已完成 %d/%d 轮）",
                  world.id, run.pass_done, math.max(1, run.max_passes or 1)))
              end
            end
            run.phase = "respawn_wait"
            run.work_refresh_next = retreated and (runtime.elapsed + 5.0) or (runtime.elapsed + WORK_REFRESH_QUERY_GAP)
            run.note = "轮间首领已抓完 · 继续等待普通工作奇波刷新"
            return
          end
          run.filler_poll_at = runtime.elapsed + 5.0
          local wait_sec = opts.respawn_wait_sec or 0
          local remain = ((run.respawn_base or runtime.elapsed) + wait_sec) - runtime.elapsed
          local unlimited_pass = world_state.is_dex_only_tour(run.mode, opts)
          local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
          local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
          if remain >= 10 and world.id > 0 then
            local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
            if rtr == "ok" then
              runtime.tp_recover_until = runtime.elapsed + 35.0
              ctx.log(string.format("轮间清首领 · 本波首领已清理完毕，撤回安全传送点继续等待野怪刷新（剩 %s）", world_state.format_countdown(remain)))
            end
          end
          run.phase = "respawn_wait"
          if remain > 0 then
            run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", world_state.format_countdown(remain), pass_tag)
          end
          return
        end
        -- 工作奇波的一轮 = 清空一波已刷新点位（在下方按实时查询结果结算），这里不再按批次自动加轮数
        if run.mode ~= "work" then
          run.pass_done = run.pass_done + 1
        end
        -- 首领巡回模式（含 tour 模式仅勾珍稀首领/珍稀首领+幻兽）：支持「清完今日全部剩余次数为止」与按轮数+双图轮替
        if world_state.is_boss_clear_tour(run.mode, opts) then
          run.boss_clear_all = run.force_boss_clear or (opts.boss_clear_all ~= false)
          if not run.boss_clear_all and run.pass_done >= run.max_passes then
            stop_run(g, string.format("已完成 %d 轮首领巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
            return
          end
          -- 按轮数模式且开启双图轮替：每跑完当前地图一轮就切去另一张地图继续下一轮
          if not run.boss_clear_all and opts.dual_map and (world.id == 100 or world.id == 101) then
            local next_city = (world.id == 100) and 101 or 100
            if #planner.build_route(next_city, run.mode, 0, 0, 0, opts, "") > 0 then
              local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
              if tr == "ok" then
                run.phase = "map_wait"
                run.map_wait_target = next_city
                run.map_wait_arrived = 0
                run.map_wait_deadline = runtime.elapsed + 45.0
                run.wait_until = runtime.elapsed + 2.0
                run.boss_last_switch_at = runtime.elapsed
                run.note = string.format("已完成%s第 %d/%d 轮，正在切换至%s…",
                  config.world_display_name(world.id), run.pass_done, run.max_passes, config.world_display_name(next_city))
                runtime.last_map_reload_at = runtime.elapsed
                runtime.tps_since_reload = 0
                runtime.tp_since_cleanup = 0
                runtime.vram_baseline_mb = 0
                runtime.vram_baseline_ready_at = runtime.elapsed + 12.0
                return
              end
            end
          end
          local live_boss = call_bridge(g, "boss_live_points()") or ""
          local summary = planner.boss_route_summary(world.id, opts, live_boss)
          run.boss_summary = summary
          local anchor = run.map_first_stop[world.id]
          local sx, sy, sz = world.x, world.y, world.z
          if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
          local new_route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss)
          if #new_route > 0 then
            ctx.log(string.format("首领巡回连刷 · 地图=%d 完成第 %d 轮，立即可刷=%d 本图余=%d只/%d次",
              world.id, run.pass_done, #new_route, summary.total_bosses_left, summary.total_remain))
            run.route = new_route
            run.target_tries = {}
            run.press_tries = {}
            run.press_zero_streak = {}
            run.press_started = {}
            run.press_last_hp = {}
            run.press_last_progress = {}
            run.kill_tries = {}
            run.kill_zero_streak = {}
            run.kill_started = {}
            run.kill_last_hp = {}
            run.kill_last_progress = {}
            run.killed_uuids = {}
            run.stop_idx = 1
            world_state.begin_map_round(world.id, run.route)
            if maybe_start_vram_reload(g, ctx, opts, "travel", true) then
              return
            end
            if runtime.tp_since_cleanup > 0 then
              world_state.maybe_cleanup_assets(g, ctx, true)
            end
            return
          end
          if summary.cooling_count > 0 then
            -- 双图轮替开启时，若本图全在冷却且距上次切图 >= 45s，优先切另一张未清完的地图清活首领
            if opts.dual_map and (world.id == 100 or world.id == 101) then
              local next_city = (world.id == 100) and 101 or 100
              if not run.boss_worlds_done[next_city] and (runtime.elapsed - (run.boss_last_switch_at or 0)) >= 45.0
                and #planner.build_route(next_city, run.mode, 0, 0, 0, opts, "") > 0 then
                local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
                if tr == "ok" then
                  run.phase = "map_wait"
                  run.map_wait_target = next_city
                  run.map_wait_arrived = 0
                  run.map_wait_deadline = runtime.elapsed + 45.0
                  run.wait_until = runtime.elapsed + 2.0
                  run.boss_last_switch_at = runtime.elapsed
                  run.note = string.format("%s首领进入刷新冷却，先切换至%s继续清次…",
                    config.world_display_name(world.id), config.world_display_name(next_city))
                  runtime.last_map_reload_at = runtime.elapsed
                  runtime.tps_since_reload = 0
                  runtime.tp_since_cleanup = 0
                  runtime.vram_baseline_mb = 0
                  runtime.vram_baseline_ready_at = runtime.elapsed + 12.0
                  return
                end
              end
            end
            local cd = (summary.min_cooldown and summary.min_cooldown > 0) and summary.min_cooldown or 70
            if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
              run.boss_wait_target_t = runtime.elapsed + cd
              run.boss_wait_poll_at = runtime.elapsed + 5.0
              run.boss_wait_deadline = runtime.elapsed + math.max(95, cd + 40)
              return
            end
            if runtime.tp_since_cleanup > 0 then
              world_state.maybe_cleanup_assets(g, ctx, true)
            end
            if cd >= 10 and world.id > 0 then
              local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
              if rtr == "ok" then
                runtime.tp_recover_until = runtime.elapsed + 35.0
                ctx.log(string.format("首领巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
              end
            end
            run.phase = "respawn_wait"
            run.boss_wait_target_t = runtime.elapsed + cd
            run.boss_wait_poll_at = runtime.elapsed + 5.0
            run.boss_wait_deadline = runtime.elapsed + math.max(95, cd + 40)
            run.note = string.format("等待首领刷新（约剩 %s）· 本图余 %d 只 / 共 %d 次",
              world_state.format_countdown(cd), summary.total_bosses_left, summary.total_remain)
            ctx.log(string.format("首领巡回等待刷新 · 地图=%d 冷却中=%d只 预计=%ds 本图余=%d只/%d次",
              world.id, summary.cooling_count, cd, summary.total_bosses_left, summary.total_remain))
            return
          end
          -- 本图目标首领今日 5/5 次数已全清
          run.boss_worlds_done[world.id] = true
          if opts.dual_map and (world.id == 100 or world.id == 101) then
            local next_city = (world.id == 100) and 101 or 100
            if not run.boss_worlds_done[next_city] then
              local tr = call_bridge(g, string.format("transfer_map(%d)", next_city))
              if tr == "ok" then
                run.phase = "map_wait"
                run.map_wait_target = next_city
                run.map_wait_arrived = 0
                run.map_wait_deadline = runtime.elapsed + 45.0
                run.wait_until = runtime.elapsed + 2.0
                run.boss_last_switch_at = runtime.elapsed
                run.note = string.format("%s目标首领次数已清完，正在切换至%s…",
                  config.world_display_name(world.id), config.world_display_name(next_city))
                runtime.last_map_reload_at = runtime.elapsed
                runtime.tps_since_reload = 0
                runtime.tp_since_cleanup = 0
                runtime.vram_baseline_mb = 0
                runtime.vram_baseline_ready_at = runtime.elapsed + 12.0
                return
              end
            end
          end
          stop_run(g, string.format("目标首领今日挑战次数已全部清完（抓%d 杀%d）", run.caught, run.killed), opts.keep_one_hp, ctx)
          return
        end
        -- 纯补图鉴模式忽略最大轮数限制，自动双图循环直到双大世界全部 5/5 补满后自动停止
        local dex_only_next = world_state.is_dex_only_tour(run.mode, opts)
        if run.mode ~= "work" and not dex_only_next and run.pass_done >= run.max_passes then
          stop_run(g, string.format("已完成 %d 轮巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
          return
        end
        if run.mode == "work" then
          -- 工作奇波：一轮 = 清空当前已刷新点位的一波。抓完当前批次先查询是否还有已刷新点位：
          -- 有则继续同一轮（不增加轮数），全部清完才计一轮并检查轮数上限。
          opts.work_player_lv = world.player_lv or 0
          local anchor_w = run.map_first_stop[world.id]
          local wx, wy, wz = world.x, world.y, world.z
          if anchor_w then wx, wy, wz = anchor_w.x, anchor_w.y, anchor_w.z end
          local live_boss_w = call_bridge(g, "boss_live_points()") or ""
          local all_route_w = planner.build_route(world.id, "work", wx, wy, wz, opts, live_boss_w)
          local ready_w = world_state.query_work_ready(g, world.id, all_route_w)
          local ready_route_w = planner.filter_work_route(all_route_w, ready_w)
          local pass_total_w = math.max(1, run.max_passes or 1)
          -- 若全图包含普通工作奇波且此时仅剩 1 分钟 CD 的首领复活，普通点位已全部清完：直接记完本轮，
          -- 避免被反复刷新的首领卡在当前轮（后续若仍有剩余轮数，会在 respawn_wait 间隙插空抓首领且不计轮数）。
          local has_more_normal = (not world_state.route_has_non_boss(all_route_w)) or world_state.route_has_non_boss(ready_route_w)
          if #ready_route_w > 0 and has_more_normal then
            ctx.log(string.format("工作奇波刷新查询 · 地图=%d 仍有 %d/%d 个点位已刷新，继续第 %d/%d 轮",
              world.id, #ready_route_w, #all_route_w, math.min(run.pass_done + 1, pass_total_w), pass_total_w))
            run.route = ready_route_w
            run.target_tries = {}
            run.press_tries = {}
            run.press_zero_streak = {}
            run.press_started = {}
            run.press_last_hp = {}
            run.press_last_progress = {}
            run.killed_uuids = {}
            run.stop_idx = 1
            run.phase = "travel"
            run.note = ""
            world_state.begin_map_round(world.id, run.route)
            return
          end
          run.pass_done = run.pass_done + 1
          if run.pass_done >= pass_total_w then
            stop_run(g, string.format("已完成 %d 轮巡回（抓%d 杀%d）", run.pass_done, run.caught, run.killed), opts.keep_one_hp, ctx)
            return
          end
        end
        local need_dex_next = (run.mode == "dex") or (run.mode == "tour" and opts.tour_dex)
        local dex_incomplete = need_dex_next and world_state.query_dex_incomplete(g) or ""
        local has_dex_data = false
        if need_dex_next then
          has_dex_data = planner.parse_dex_incomplete(dex_incomplete)
        end
        -- 双图轮替（新芽山谷 100 <-> 弗利斯城邦 101）：巡回星结 / 工作奇波按开关启用，纯补图鉴默认始终启用
        if (opts.dual_map or dex_only_next) and (run.mode == "tour" or run.mode == "work" or run.mode == "route" or run.mode == "dex") and (world.id == 100 or world.id == 101) then
          local next_city = (world.id == 100) and 101 or 100
          local next_opts = {}
          for key, value in pairs(opts) do next_opts[key] = value end
          next_opts.work_player_lv = world.player_lv or 0
          local next_route = planner.build_route(next_city, run.mode, world.x, world.y, world.z, next_opts, "", dex_incomplete)
          if #next_route > 0 then
            local res = call_bridge(g, string.format("transfer_map(%d)", next_city))
            if res == "ok" then
              run.phase = "map_wait"
              run.map_wait_target = next_city
              run.map_wait_arrived = 0
              run.map_wait_deadline = runtime.elapsed + 45.0
              run.wait_until = runtime.elapsed + 2.0
              run.note = string.format("正在切换大地图至%s…", config.world_display_name(next_city))
              runtime.last_map_reload_at = runtime.elapsed
              runtime.tps_since_reload = 0
              runtime.tp_since_cleanup = 0
              runtime.vram_baseline_mb = 0
              runtime.vram_baseline_ready_at = runtime.elapsed + 12.0
              return
            end
          else
            if not run.dual_skip_logged[next_city] then
              run.dual_skip_logged[next_city] = true
              ctx.log(string.format("双图轮替 · 跳过地图%d：没有符合当前筛选条件的点位（本次运行后续静默跳过）", next_city))
            end
          end
        end
        -- 补图鉴留守前先核实本图是否还有未满图鉴物种：全满则直接完成收工，不再白等 600 秒
        if run.mode == "dex" and has_dex_data then
          local remain_here = planner.build_route(world.id, "dex", world.x, world.y, world.z, opts, "", dex_incomplete)
          if #remain_here == 0 then
            stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
            return
          end
        end
        -- 工作奇波：不按时间倒计时，轮末先触发显存/资源清理并撤回安全传送点，再进入实时查询轮询等待点位刷新
        if run.mode == "work" then
          if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
            run.work_refresh_next = runtime.elapsed + 5.0
            return
          end
          if runtime.tp_since_cleanup > 0 then
            world_state.maybe_cleanup_assets(g, ctx, true)
          end
          local retreated = false
          if world.id > 0 then
            local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
            if rtr == "ok" then
              retreated = true
              runtime.tp_recover_until = runtime.elapsed + 35.0
              ctx.log(string.format("巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
            end
          end
          run.phase = "respawn_wait"
          run.work_refresh_next = retreated and (runtime.elapsed + 5.0) or (runtime.elapsed + WORK_REFRESH_QUERY_GAP)
          run.note = "等待工作奇波刷新 · 查询全图点位…"
          ctx.log(string.format("巡回等待刷新 · 地图=%d 第 %d 轮已完成（抓%d），改为查询全图工作点位实时刷新状态",
            world.id, run.pass_done, run.caught))
          return
        end
        -- 本图留守准备下一轮：按本轮第 1 站开刷时间补足刷新冷却，并在安全边界检查是否需要跨图清显存
        local wait_sec = opts.respawn_wait_sec or 0
        local prev_start = run.map_round_started[world.id]
        if prev_start and wait_sec > 0 and (prev_start + wait_sec) > runtime.elapsed then
          local remain = (prev_start + wait_sec) - runtime.elapsed
          local unlimited_pass = (run.mode == "dex")
          local next_pass = unlimited_pass and (run.pass_done + 1) or math.min(run.pass_done + 1, math.max(1, run.max_passes))
          local pass_tag = unlimited_pass and string.format("第 %d 轮", next_pass) or string.format("第 %d/%d 轮", next_pass, run.max_passes)
          run.respawn_base = prev_start
          if maybe_start_vram_reload(g, ctx, opts, "respawn_wait", true) then
            return
          end
          if runtime.tp_since_cleanup > 0 then
            world_state.maybe_cleanup_assets(g, ctx, true)
          end
          if remain >= 10 and world.id > 0 then
            local rtr = call_bridge(g, string.format("transfer_map(%d)", world.id))
            if rtr == "ok" then
              runtime.tp_recover_until = runtime.elapsed + 35.0
              ctx.log(string.format("巡回等待刷新 · 已撤回本图安全传送点 地图=%d（脱离刷怪点 AOI 清理残影）", world.id))
            end
          end
          run.phase = "respawn_wait"
          run.note = string.format("等待野怪刷新（剩 %s）· 准备%s", world_state.format_countdown(remain), pass_tag)
          ctx.log(string.format("巡回等待刷新 · 地图=%d 第 %d 轮已耗时=%.0fs 需等待=%s 准备%s",
            world.id, run.pass_done, runtime.elapsed - prev_start, world_state.format_countdown(remain), pass_tag))
          return
        end
        local live_boss = call_bridge(g, "boss_live_points()") or ""
        opts.work_player_lv = world.player_lv or 0
        local anchor = run.map_first_stop[world.id]
        local sx, sy, sz = world.x, world.y, world.z
        if anchor then sx, sy, sz = anchor.x, anchor.y, anchor.z end
        run.route = planner.build_route(world.id, run.mode, sx, sy, sz, opts, live_boss, dex_incomplete)
        if #run.route == 0 then
          if run.mode == "dex" and has_dex_data then
            stop_run(g, string.format("大世界奇波图鉴已全部补满（共抓 %d 只）", run.caught), opts.keep_one_hp, ctx)
          else
            stop_run(g, config.format_no_route_note(opts, false), opts.keep_one_hp, ctx)
          end
          return
        end
        run.target_tries = {}
        run.press_tries = {}
        run.press_zero_streak = {}
        run.press_started = {}
        run.press_last_hp = {}
        run.press_last_progress = {}
        run.killed_uuids = {}
        run.stop_idx = 1
        world_state.begin_map_round(world.id, run.route)
        if maybe_start_vram_reload(g, ctx, opts, "travel", true) then
          return
        end
        if runtime.tp_since_cleanup > 0 then
          world_state.maybe_cleanup_assets(g, ctx, true)
        end
        return
      end
      if maybe_start_vram_reload(g, ctx, opts, "travel", false) then
        return
      end
      if runtime.tp_since_cleanup >= CLEANUP_EVERY_TPS then
        world_state.maybe_cleanup_assets(g, ctx, false)
      end
      ctx.log(string.format("巡回传送诊断 · 开始 模式=%s 地图=%d 站点=%d/%d %s 起点=(%.2f,%.2f,%.2f) 目标=(%.2f,%.2f,%.2f)",
        run.mode, world.id, run.stop_idx, #run.route, stop.name or "", world.x, world.y, world.z, stop.x, stop.y, stop.z))
      runtime.tp_trace = nil
      local res = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,8.0)", stop.x, stop.y, stop.z))
      if res ~= "ok" then
        ctx.log("巡回传送诊断 · 启动失败 " .. tostring(res))
        run.stop_idx = run.stop_idx + 1
        run.note = "跳过无法到达的点位"
        return
      end
      runtime.tp_trace = { world = world.id, x = stop.x, y = stop.y, z = stop.z }
      run.tp_holding = true
      run.phase = "landing"
      local stop_label = stop.name or ""
      if stop.boss_remain ~= nil and stop.boss_max ~= nil and stop.boss_max > 0 then
        stop_label = string.format("%s（今日剩 %d/%d）", stop_label, stop.boss_remain, stop.boss_max)
      end
      run.note = string.format("等待地形加载: %s", stop_label)
      return
    end

    -- 等待原生传送到位（由 on_tick 每帧驱动 tp_tick）
    if run.phase == "revive_return" then
      if not run.tp_holding then
        run.phase = "work"
        run.wait_until = runtime.elapsed + 0.5
        run.note = "已返回阵亡前位置，继续附近星结"
      end
      return
    end

    if run.phase == "landing" then
      if not run.tp_holding then
        run.phase = "settle"
        run.wait_until = runtime.elapsed + opts.settle_sec
      end
      return
    end

    -- 等待超距目标短距拉近到位
    if run.phase == "approach" then
      if not run.tp_holding then
        run.approach_target_uuid = nil
        run.phase = "work"
        run.wait_until = runtime.elapsed + 0.35
      end
      return
    end

    -- 落地等待实体加载（若仍处于 loading 或 AOI 暂停，顺延等待，绝不在加载中耗尽落地时间）
    if run.phase == "settle" then
      if not world_state.scene_fully_settled() then
        run.wait_until = runtime.elapsed + opts.settle_sec
        return
      end
      if runtime.elapsed < run.wait_until then return end
      run.phase = "work"
      run.stop_until = runtime.elapsed + opts.stay_sec
      run.stop_hard_until = runtime.elapsed + math.max(opts.stay_sec * 4.0, 45.0)
      run.stop_throws = 0
      run.stop_cleared_next_check = 0
      run.stop_all_map_ids_zero = false
      run.empty_confirm_since = 0
      run.empty_confirm_scans = 0
      run.uncatchable_wait = {}
      run.approach_tries = {}
      run.approach_target_uuid = nil
      return
    end

    local function extend_stop_window(extra_sec)
      if run.mode == "nearby" or run.once_mode then return end
      local want = runtime.elapsed + (extra_sec or 3.0)
      if run.stop_hard_until > 0 and want > run.stop_hard_until then
        want = run.stop_hard_until
      end
      if want > run.stop_until then
        run.stop_until = want
      end
    end

    -- 等待当前星结事务结果
    if run.phase == "catch_wait" then
      local poll = call_bridge(g, "catch_poll()")
      if type(poll) ~= "string" then return end
      local st, _, err = poll:match("^([^|]*)|([^|]*)|(.*)$")
      if st == "running" then return end
      local cur_t = run.current_target
      if st == "ok" then
        run.caught = run.caught + 1
        run.note = "星结成功: " .. (cur_t and cur_t.name or "")
        if cur_t and cur_t.uuid then
          run.uncatchable_wait[cur_t.uuid] = nil
        end
        if cur_t and planner.is_mythical_boss(cur_t.pet_id) then
          world_state.mark_mythical_spent_this_week(g, ctx, "本周已成功星结 " .. tostring(cur_t.name or ""))
        end
        extend_stop_window(3.0)
      elseif st == "miss" then
        run.missed = run.missed + 1
        run.note = "星结挣脱，准备重试"
        if cur_t and cur_t.uuid then
          local uw = run.uncatchable_wait[cur_t.uuid]
          if uw and uw.probed then
            uw.probe_accepted = true
          end
        end
        -- 挣脱后奇波会有短暂弹球动画/不可星结窗口，顺延停留避免半途飞走
        extend_stop_window(3.5)
      elseif st == "fail" then
        run.missed = run.missed + 1
        run.note = "星结异常: " .. tostring(err)
        local err_s = tostring(err or "")
        local uw = cur_t and cur_t.uuid and run.uncatchable_wait[cur_t.uuid] or nil
        if cur_t and cur_t.uuid and (
          (uw and uw.probed) or
          err_s:find("^catch_err_") or
          err_s:find("^card_err_")
        ) then
          local max_t = planner.effective_max_tries(cur_t, opts)
          run.target_tries[cur_t.uuid] = max_t
          if err_s == "catch_err_15145" and planner.is_mythical_boss(cur_t.pet_id) then
            world_state.mark_mythical_spent_this_week(g, ctx, "服务器返回15145(本周无余次)")
            extend_stop_window(8.0)
            ctx.log(string.format("幻域兽次数用尽 · 目标=%s 实体=%d 转为原地直接击杀",
              tostring(cur_t.name or ""), tonumber(cur_t.eid) or 0))
          end
          pcall(call_bridge, g, "dismiss_popups(true)")
          ctx.log(string.format("星结跳过 · 服务器拒绝 目标=%s 实体=%d 原因=%s",
            tostring(cur_t.name or ""), tonumber(cur_t.eid) or 0, err_s))
        else
          extend_stop_window(2.5)
        end
      end
      run.current_target = nil
      if run.once_mode then
        stop_run(g, run.note, opts.keep_one_hp, ctx)
        return
      end
      run.phase = "work"
      run.wait_until = runtime.elapsed + (st == "ok" and 0.15 or 0.45)
      return
    end

    -- work 阶段：扫描并挑一个目标执行星结或击杀
    if run.phase == "work" then
      -- 严格保护：仍在 loading / AOI 暂停 / 传送态时绝不空扫、绝不扣停留时间、绝不提前离站
      if not world_state.scene_fully_settled() then
        run.empty_confirm_since = 0
        run.empty_confirm_scans = 0
        if run.mode ~= "nearby" and not run.once_mode then
          extend_stop_window(math.max(opts.settle_sec, 2.5))
        end
        return
      end
      if runtime.elapsed < run.wait_until then return end
      world_state.refresh_scan(g, ctx)
      -- 若扫描结果已确认客户端本周无幻域兽次数，立即写入本周持久化标记（周一 04:00 重置）
      for _, m in ipairs(runtime.last_monsters) do
        if m.is_boss and planner.is_mythical_boss(m.pet_id)
          and (m.mythical_catch_avail == false or m.catch_reject == 6) then
          world_state.mark_mythical_spent_this_week(g, ctx, "客户端确认本周无余次")
          break
        end
      end
      opts.work_player_lv = world.player_lv or 0
      opts.mythical_exhausted = world_state.is_mythical_spent_this_week(g)
      local keywords = (run.mode == "boss") and planner.boss_keywords(opts) or planner.parse_keywords(opts.keywords)
      local work_set = nil
      if run.mode == "work" then
        local cur_th = planner.resolve_work_thresholds(
          opts.work_jobs or opts.work_job, world.player_lv or 0,
          opts.work_score_mode, opts.work_job_scores, opts.work_min_score)
        work_set = planner.work_pet_set(opts.work_jobs or opts.work_job, world.player_lv, cur_th)
      end
      local decide_opts = opts
      if run.once_unfiltered then
        decide_opts = {}
        for k, v in pairs(opts) do decide_opts[k] = v end
        decide_opts.once_unfiltered = true
      end

      -- 附近星结模式：定期清理已离开视野的旧 UUID，并允许达重试上限的目标在冷却后恢复重试
      if run.mode == "nearby" and not run.once_mode then
        local alive_uuids = {}
        for _, m in ipairs(runtime.last_monsters) do
          if m.uuid and m.uuid ~= "" then alive_uuids[m.uuid] = true end
        end
        for u in pairs(run.target_tries) do
          if not alive_uuids[u] then
            run.target_tries[u] = nil
            run.press_tries[u] = nil
            run.press_zero_streak[u] = nil
            run.press_started[u] = nil
            run.press_last_hp[u] = nil
            run.press_last_progress[u] = nil
            run.uncatchable_wait[u] = nil
            run.approach_tries[u] = nil
            run.target_cooldown_until[u] = nil
          elseif run.target_cooldown_until[u] and runtime.elapsed >= run.target_cooldown_until[u] then
            run.target_tries[u] = nil
            run.press_tries[u] = nil
            run.press_zero_streak[u] = nil
            run.press_started[u] = nil
            run.press_last_hp[u] = nil
            run.press_last_progress[u] = nil
            run.uncatchable_wait[u] = nil
            run.approach_tries[u] = nil
            run.target_cooldown_until[u] = nil
          end
        end
      end

      local function uncatchable_wait_sec_for(m)
        if m then
          local hp = tonumber(m.hp) or 0
          local mhp = tonumber(m.max_hp) or 0
          if hp <= 5 or (mhp > 0 and (hp / mhp) <= 0.12) then
            return UNCATCHABLE_LOW_HP_WAIT_SEC
          end
        end
        return UNCATCHABLE_WAIT_SEC
      end

      local function target_weaken_goal(m)
        if m.hostile == false or m.max_hp <= 0 then return false, 0 end
        local ratio = m.hp / m.max_hp
        -- 官方客户端明确报 4（HpAbove）或配表存在明确捕捉血线 catch_ratio 时，无论首领还是普通奇波都先压到血线以下
        if m.catch_reject == 4 then
          local goal = (m.catch_ratio and m.catch_ratio > 0) and math.max(0.05, m.catch_ratio - 0.04) or 0.15
          return true, goal
        end
        if (not m.is_boss) and m.catch_ratio and m.catch_ratio > 0 and ratio > math.max(0.05, m.catch_ratio - 0.02) then
          return true, math.max(0.05, m.catch_ratio - 0.04)
        end
        -- 世界首领普遍带有 catchHp 捕捉血线门槛（15%~30%），待抓首领强制安全锁 1 血并压到捕捉线以下
        if m.is_boss then
          local goal = (m.catch_ratio and m.catch_ratio > 0) and math.max(0.05, m.catch_ratio - 0.04) or 0.15
          if (m.catch_ratio and m.catch_ratio > 0 and ratio > math.max(0.05, m.catch_ratio - 0.02))
            or ((not m.catchable) and ratio > 0.15)
            or (opts.press_hp and ratio > 0.15) then
            return true, goal
          end
          return false, 0
        end
        -- 普通奇波压血策略：普通色非稀有怪「首投免压血直投、挣脱再压至 ≤5%」，
        -- 让高捕率怪（水岩灵/落星猫等）1 球秒抓零进战，低捕率怪（蓝角刺等）挣脱后直接压到底拉满捕获率；
        -- 异色/闪光/星彩/稀有怪仍保持首投前压血稳抓。
        if opts.press_hp then
          local tries = run.target_tries[m.uuid] or 0
          local is_high_val = (tonumber(m.special) or 0) > 0 or m.rare
          if (tries >= 1 or is_high_val) and ratio > 0.08 then
            return true, 0.05
          end
        end
        return false, 0
      end

      local pick_ready, pick_far_ready, pick_pending, pick_kill = nil, nil, nil, nil
      local nearby_alive = 0
      local inspect_range = math.max(opts.range or 45, 55)
      for _, m in ipairs(runtime.last_monsters) do
        if (m.dist or 9999) <= inspect_range then
          nearby_alive = nearby_alive + 1
        end
        local act = planner.decide_action(m, run.mode, decide_opts, work_set, keywords)
        if act == "catch" then
          local tries = run.target_tries[m.uuid] or 0
          local max_t = planner.effective_max_tries(m, opts)
          if tries < max_t then
            local ptries = run.press_tries[m.uuid] or 0
            local max_press = m.is_boss and 120 or 10
            local want_weaken = target_weaken_goal(m)
            local need_weaken = want_weaken and ptries < max_press
            local uw = run.uncatchable_wait[m.uuid]
            local ready_now = (not opts.require_catchable) or m.catchable or need_weaken or (uw and (runtime.elapsed - uw.since) >= uncatchable_wait_sec_for(m))
            local in_approach_range = (m.dist or 9999) <= CATCH_APPROACH_DIST
            if ready_now and in_approach_range then
              if not pick_ready then pick_ready = m end
            elseif ready_now then
              if not pick_far_ready then pick_far_ready = m end
            else
              if not pick_pending then pick_pending = m end
            end
          elseif run.mode == "nearby" and not run.once_mode and not run.target_cooldown_until[m.uuid] then
            run.target_cooldown_until[m.uuid] = runtime.elapsed + NEARBY_RETRY_COOLDOWN
          end
        elseif act == "kill" and not run.killed_uuids[m.uuid] then
          if not pick_kill then pick_kill = m end
        end
      end
      local pick_catch = pick_ready or pick_far_ready or pick_pending
      if pick_catch or pick_kill then
        run.empty_confirm_since = 0
        run.empty_confirm_scans = 0
      end

      if pick_catch then
        local max_target_tries = planner.effective_max_tries(pick_catch, opts)
        local pick_opts = opts
        if opts.mode ~= run.mode then
          pick_opts = {}
          for k, v in pairs(opts) do pick_opts[k] = v end
          pick_opts.mode = run.mode
        end
        local ball, ball_reason = planner.pick_ball(pick_catch, world.cards, world.cur_ball, pick_opts)
        if ball <= 0 then
          if ball_reason == "custom_shiny_missing" then
            local custom_order = planner.parse_card_priority(pick_opts.custom_shiny_card_priority)
            local card_labels = {}
            for _, cid in ipairs(custom_order) do
              local cname = config.card_names[cid]
              card_labels[#card_labels + 1] = cname and (cname .. "星结卡") or ("#" .. tostring(cid))
            end
            local cards_text = table.concat(card_labels, " / ")
            local pet_name = tostring(pick_catch.name or "奇波")
            local stop_msg = string.format("已发现【%s】纯闪光奇波，暂无指定星结卡，已就地停手", pet_name)
            results.emit_shiny_card_alert(ctx, {
              clock = math.floor(runtime.elapsed or 0),
              pet_id = pick_catch.pet_id,
              pet_name = pet_name,
              cards_label = cards_text,
              mode = run.mode,
              map_name = config.world_display_name(world.id),
            })
            results.event(nil, "event", "", pet_name, nil, nil,
              cards_text ~= "" and ("纯闪光暂无指定星结卡（" .. cards_text .. "），已就地停手") or "纯闪光暂无指定星结卡，已就地停手")
            results.flush(ctx)
            ctx.log(string.format("星结停手 · 已发现【%s】纯闪光(pet_id=%d)，指定星结卡(%s)无库存，已就地停手等待手动处理",
              pet_name, tonumber(pick_catch.pet_id) or 0, cards_text))
            stop_run(g, stop_msg, opts.keep_one_hp, ctx)
            return
          end
          if opts.auto_craft then
            local normal_order = planner.effective_card_order(opts.normal_card_priority, opts.normal_ball, false)
            local craft_id = normal_order[1] or 0
            if craft_id > 0 then
              call_bridge(g, string.format("craft_card(%d,%d)", craft_id, opts.craft_target))
            end
          end
          stop_run(g, "背包无可用星结卡，已停止", opts.keep_one_hp, ctx)
          return
        end
        -- 超距目标先拉近再压血/投卡，彻底杜绝 >32m 协议直投触发服务器 21607「星结异常」
        local dist_now = tonumber(pick_catch.dist) or 0
        if dist_now > CATCH_APPROACH_DIST then
          local auuid = pick_catch.uuid
          local atries = run.approach_tries[auuid] or 0
          if run.mode ~= "nearby" and atries < CATCH_APPROACH_MAX_TRIES then
            local dx = (world.x or pick_catch.x) - pick_catch.x
            local dz = (world.z or pick_catch.z) - pick_catch.z
            local hd = math.sqrt(dx * dx + dz * dz)
            local ax, ay, az = pick_catch.x, pick_catch.y, pick_catch.z
            if hd > 6.5 then
              local k = 6.0 / hd
              ax = pick_catch.x + dx * k
              az = pick_catch.z + dz * k
            end
            run.approach_tries[auuid] = atries + 1
            local ares = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,6.0)", ax, ay, az))
            if ares == "ok" then
              runtime.tp_trace = { world = world.id, x = ax, y = ay, z = az }
              run.tp_holding = true
              run.phase = "approach"
              run.approach_target_uuid = auuid
              run.uncatchable_wait[auuid] = nil
              if run.stop_hard_until > 0 and (runtime.elapsed + 8.0) > run.stop_hard_until then
                run.stop_hard_until = runtime.elapsed + 8.0
              end
              extend_stop_window(8.0)
              run.note = string.format("靠近目标: %s (%.1fm)", pick_catch.name, dist_now)
              ctx.log(string.format("星结靠近 · 目标超距先拉近 目标=%s 实体=%d 距=%.1fm 第%d/%d次 落点=(%.2f,%.2f,%.2f)",
                tostring(pick_catch.name or ""), pick_catch.eid, dist_now, atries + 1, CATCH_APPROACH_MAX_TRIES, ax, ay, az))
              return
            else
              ctx.log(string.format("星结靠近 · 启动失败 目标=%s 实体=%d 距=%.1fm 原因=%s",
                tostring(pick_catch.name or ""), pick_catch.eid, dist_now, tostring(ares)))
            end
          end
          if dist_now > CATCH_DIRECT_THROW_MAX_DIST then
            run.note = string.format("%s 距离过远，跳过", pick_catch.name)
            ctx.log(string.format("星结跳过 · 超出安全星结距离，放弃强投 目标=%s 实体=%d 距=%.1fm",
              tostring(pick_catch.name or ""), pick_catch.eid, dist_now))
            run.target_tries[auuid] = max_target_tries
            run.wait_until = runtime.elapsed + 0.35
            return
          end
        end
        -- 首领自动安全压血至 catchHp 以下 / 普通奇波按 press_hp 压血（锁 1 血兜底绝不打死）
        local ptries = run.press_tries[pick_catch.uuid] or 0
        local max_press = pick_catch.is_boss and 120 or 10
        local want_weaken, stop_ratio = target_weaken_goal(pick_catch)
        if want_weaken and ptries < max_press then
          local puuid = pick_catch.uuid
          run.press_started[puuid] = run.press_started[puuid] or runtime.elapsed
          local prev_php = run.press_last_hp[puuid]
          local burst = pick_catch.is_boss and 16 or 8
          local raw_hit = call_bridge(g, string.format("hit_entity_ex(%d,%d,true,%.3f)", pick_catch.eid, burst, stop_ratio))
          local hits_s, _, hp_s, mhp_s = tostring(raw_hit or "0|0|0|1|1"):match("^(%d+)|(%d+)|([^|]+)|([^|]+)")
          local hits = tonumber(hits_s) or 0
          local hp_now = tonumber(hp_s) or pick_catch.hp
          local mhp_now = tonumber(mhp_s) or pick_catch.max_hp
          local pct = (mhp_now > 0) and ((hp_now / mhp_now) * 100) or 0
          if prev_php == nil or hp_now < prev_php - 0.5 then
            run.press_last_hp[puuid] = hp_now
            run.press_last_progress[puuid] = runtime.elapsed
          end
          run.press_tries[puuid] = ptries + 1
          run.note = string.format("安全压血中: %s (%.0f%%)", pick_catch.name, pct)
          if hits == 0 then
            local z = (run.press_zero_streak[puuid] or 0) + 1
            run.press_zero_streak[puuid] = z
            if z >= 6 then
              run.press_tries[puuid] = max_press
            end
          else
            run.press_zero_streak[puuid] = 0
          end
          local press_spent = runtime.elapsed - (run.press_started[puuid] or runtime.elapsed)
          local press_stall = runtime.elapsed - (run.press_last_progress[puuid] or run.press_started[puuid] or runtime.elapsed)
          if pick_catch.is_boss and (press_spent >= 45.0 or (press_stall >= 12.0 and run.press_tries[puuid] >= 6)) then
            run.press_tries[puuid] = max_press
          end
          if run.stop_hard_until > 0 and (runtime.elapsed + 6.0) > run.stop_hard_until then
            run.stop_hard_until = runtime.elapsed + 6.0
          end
          extend_stop_window(4.5)
          run.wait_until = runtime.elapsed + 0.16
          return
        end
        -- 官方客户端明确返回非血量拒绝码（如 6=周限幻域兽次数用尽 / 不可星结状态），严禁强投触发游戏弹窗
        if pick_catch.catch_reject and pick_catch.catch_reject > 0 and pick_catch.catch_reject ~= 4 then
          if pick_catch.catch_reject == 6 and planner.is_mythical_boss(pick_catch.pet_id) then
            world_state.mark_mythical_spent_this_week(g, ctx, "客户端拒绝码6(本周无余次)")
            run.note = string.format("%s 本周已无星结次数，直接击杀", pick_catch.name)
            ctx.log(string.format("幻域兽无余次 · 转直接击杀 目标=%s 实体=%d 拒绝码=%d",
              tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.catch_reject))
            extend_stop_window(8.0)
            run.wait_until = runtime.elapsed + 0.15
            return
          end
          run.note = string.format("%s 当前不可星结，跳过", pick_catch.name)
          ctx.log(string.format("星结跳过 · 客户端明确不可星结 目标=%s 实体=%d 拒绝码=%d 血=%.0f/%.0f",
            tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.catch_reject, pick_catch.hp or 0, pick_catch.max_hp or 0))
          run.target_tries[pick_catch.uuid] = max_target_tries
          run.wait_until = runtime.elapsed + 0.35
          return
        end
        -- 世界首领血量仍未压到捕捉线以下（如出生无敌/免疫导致压血失败）时，严禁满血强投触发 21607 报错
        if pick_catch.is_boss and (want_weaken or pick_catch.catch_reject == 4) then
          run.note = string.format("%s 血量未压至捕捉线，跳过", pick_catch.name)
          ctx.log(string.format("星结跳过 · 首领血量未达捕捉线，放弃直投 目标=%s 实体=%d 血=%.0f/%.0f 拒绝码=%d",
            tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.hp or 0, pick_catch.max_hp or 0, pick_catch.catch_reject or -1))
          run.target_tries[pick_catch.uuid] = max_target_tries
          run.wait_until = runtime.elapsed + 0.35
          return
        end
        if opts.require_catchable and not pick_catch.catchable then
          if pick_catch.table_catchable == false then
            run.note = string.format("%s 不可星结，跳过", pick_catch.name)
            ctx.log(string.format("星结跳过 · 物种不可星结 目标=%s 实体=%d 距=%.1fm",
              tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0))
            run.target_tries[pick_catch.uuid] = max_target_tries
            run.wait_until = runtime.elapsed + 0.35
            return
          end
          local uw = run.uncatchable_wait[pick_catch.uuid]
          local need_wait_sec = uncatchable_wait_sec_for(pick_catch)
          if not uw then
            run.uncatchable_wait[pick_catch.uuid] = { since = runtime.elapsed, probed = false, probe_accepted = false }
            run.note = string.format("等待可星结状态: %s", pick_catch.name)
            extend_stop_window(3.0)
            run.wait_until = runtime.elapsed + 0.25
            return
          end
          local waited = runtime.elapsed - uw.since
          if not uw.probe_accepted and waited < need_wait_sec then
            run.note = string.format("等待可星结状态: %s", pick_catch.name)
            extend_stop_window(2.5)
            run.wait_until = runtime.elapsed + 0.25
            return
          end
          if not uw.probed then
            uw.probed = true
            ctx.log(string.format("星结兜底 · 客户端暂判不可星结(已等%.1fs)，尝试协议直投 目标=%s 实体=%d 距=%.1fm 血=%.0f/%.0f",
              waited, tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0, pick_catch.hp or 0, pick_catch.max_hp or 0))
          elseif not uw.probe_accepted then
            run.note = string.format("%s 暂不可星结，跳过", pick_catch.name)
            ctx.log(string.format("星结跳过 · 客户端持续不可星结 目标=%s 实体=%d 距=%.1fm 血=%.0f/%.0f",
              tostring(pick_catch.name or ""), pick_catch.eid, pick_catch.dist or 0, pick_catch.hp or 0, pick_catch.max_hp or 0))
            run.target_tries[pick_catch.uuid] = max_target_tries
            run.wait_until = runtime.elapsed + 0.35
            return
          end
        elseif pick_catch.catchable then
          run.uncatchable_wait[pick_catch.uuid] = nil
        end
        run.target_tries[pick_catch.uuid] = (run.target_tries[pick_catch.uuid] or 0) + 1
        local name = tostring(pick_catch.name or ""):gsub("[%c]", " ")
        local res = call_bridge(g, string.format("catch_begin(%d,%d,%q)", pick_catch.eid, ball, name))
        if res == "ok" then
          run.stop_throws = run.stop_throws + 1
          extend_stop_window(3.5)
          local kind_tag = pick_catch.is_boss and "首领" or (pick_catch.special > 0 and planner.special_label(pick_catch.special) or "普通")
          ctx.log(string.format("星结卡 · 已提交 目标=%s(%s) 实体=%d 卡=%s(%d) 第%d/%d次",
            name, kind_tag, pick_catch.eid, config.card_names[ball] or "未知", ball, run.target_tries[pick_catch.uuid], max_target_tries))
          run.current_target = pick_catch
          local card_label = config.card_names[ball] and (config.card_names[ball] .. "卡") or ("卡" .. tostring(ball))
          run.note = string.format("星结提交中: %s（%s）", pick_catch.name, card_label)
          run.phase = "catch_wait"
          return
        else
          run.note = "提交星结失败: " .. tostring(res)
          ctx.log(string.format("星结卡 · 提交失败 目标=%s 实体=%d 选卡=%s(%d) 原因=%s",
            name, pick_catch.eid, config.card_names[ball] or "未知", ball, tostring(res)))
          if run.once_mode then stop_run(g, run.note, opts.keep_one_hp, ctx); return end
          extend_stop_window(2.5)
          run.wait_until = runtime.elapsed + 0.5
          return
        end
      end

      if pick_kill then
        local uuid = pick_kill.uuid
        run.kill_started[uuid] = run.kill_started[uuid] or runtime.elapsed
        run.kill_tries[uuid] = (run.kill_tries[uuid] or 0) + 1
        local prev_hp = run.kill_last_hp[uuid]
        local raw_hit = call_bridge(g, string.format("hit_entity_ex(%d,16,false,0)", pick_kill.eid))
        local hits_s, dead_s, hp_s, mhp_s = tostring(raw_hit or "0|0|0|1|1"):match("^(%d+)|(%d+)|([^|]+)|([^|]+)")
        local hits = tonumber(hits_s) or 0
        local dead = (tonumber(dead_s) or 0) == 1
        local hp_now = tonumber(hp_s) or pick_kill.hp
        local mhp_now = tonumber(mhp_s) or pick_kill.max_hp
        local pct = (mhp_now > 0) and ((hp_now / mhp_now) * 100) or 0
        if prev_hp == nil or hp_now < prev_hp - 0.5 then
          run.kill_last_hp[uuid] = hp_now
          run.kill_last_progress[uuid] = runtime.elapsed
        end
        local spent_sec = runtime.elapsed - (run.kill_started[uuid] or runtime.elapsed)
        local stall_sec = runtime.elapsed - (run.kill_last_progress[uuid] or run.kill_started[uuid] or runtime.elapsed)
        if hits == 0 then
          run.kill_zero_streak[uuid] = (run.kill_zero_streak[uuid] or 0) + 1
        else
          run.kill_zero_streak[uuid] = 0
        end
        if dead then
          run.killed_uuids[uuid] = true
          run.killed = run.killed + 1
          results.set_killed(run.killed)
          run.note = "已击杀普通首领: " .. pick_kill.name
          ctx.log(string.format("首领击杀 · 确认击杀 目标=%s 实体=%d 耗时=%.1fs 轮次=%d",
            tostring(pick_kill.name or ""), pick_kill.eid, spent_sec, run.kill_tries[uuid]))
          results.event(nil, "event", "", "", nil, nil, string.format("%s已击杀", tostring(pick_kill.name or "目标")))
          run.stop_throws = run.stop_throws + 1
          extend_stop_window(2.0)
          run.wait_until = runtime.elapsed + 0.40
        elseif spent_sec >= 45.0 or (stall_sec >= 12.0 and run.kill_tries[uuid] >= 6) or (run.kill_zero_streak[uuid] or 0) >= 6 then
          run.killed_uuids[uuid] = true
          run.note = string.format("击杀超时跳过: %s (剩%.0f%%)", pick_kill.name, pct)
          ctx.log(string.format("首领击杀 · 超时跳过 目标=%s 实体=%d 剩余血量=%.0f/%.0f(%.0f%%) 耗时=%.1fs 停滞=%.1fs 轮次=%d",
            tostring(pick_kill.name or ""), pick_kill.eid, hp_now, mhp_now, pct, spent_sec, stall_sec, run.kill_tries[uuid]))
          run.wait_until = runtime.elapsed + 0.5
        else
          -- 持续追伤直到真正死亡（兼容多管血条与转阶段无敌）
          run.note = string.format("击杀普通首领中: %s (%.0f%%)", pick_kill.name, pct)
          if run.stop_hard_until > 0 and (runtime.elapsed + 6.0) > run.stop_hard_until then
            run.stop_hard_until = runtime.elapsed + 6.0
          end
          extend_stop_window(4.5)
          run.wait_until = runtime.elapsed + 0.15
        end
        return
      end

      if run.once_mode then
        stop_run(g, "附近未找到符合条件的目标", opts.keep_one_hp, ctx)
        return
      end

      -- 巡回模式：确认已加载完毕且周边已刷出实体但无命中目标时，复核满 2 秒可安全提前跳下一站；
      -- 若处于 loading/AOI 暂停或周边尚无实体（可能仍在延迟流式加载），绝不提前离站，等待完整 stay_sec。
      if run.mode ~= "nearby" then
        -- 含首领的巡回中，若当前首领站刚落地已被出战奇波/外部伤害击杀（dead=1），补记击杀并立刻离站不再白等 10 秒
        local cur_stop_node = run.route[run.stop_idx]
        local stop_is_boss = (cur_stop_node == nil) or (cur_stop_node.kind == "b")
        if world_state.has_boss_in_run(run.mode, opts) and stop_is_boss and world_state.scene_fully_settled() and run.stop_throws == 0 then
          local ok_db, db_raw = pcall(call_bridge, g, "has_dead_boss_nearby(55)")
          if ok_db and type(db_raw) == "string" then
            local dead_eid_s, dead_name = db_raw:match("^1|(%d+)|(.*)$")
            local dead_eid = tonumber(dead_eid_s) or 0
            if dead_eid > 0 then
              local dkey = "dead_eid:" .. tostring(dead_eid)
              if not run.killed_uuids[dkey] then
                run.killed_uuids[dkey] = true
                run.killed = run.killed + 1
                results.set_killed(run.killed)
                local bname = (dead_name ~= "" and dead_name) or (cur_stop_node and cur_stop_node.name) or "首领"
                run.note = "已击杀首领: " .. bname
                ctx.log(string.format("首领击杀 · 确认击杀（队伍/外部伤害） 目标=%s 实体=%d", bname, dead_eid))
                results.event(nil, "event", "", "", nil, nil, string.format("%s已击杀", bname))
              end
              run.stop_throws = run.stop_throws + 1
              run.empty_confirm_since = 0
              run.empty_confirm_scans = 0
              run.stop_idx = run.stop_idx + 1
              run.phase = "travel"
              return
            end
          end
        end

        local can_early_leave = (run.mode == "dex")
          or (run.mode == "work")
          or (run.mode == "route" and (opts.rarity_filter ~= "all" or #keywords > 0))
          or (run.mode == "tour" and not world_state.is_boss_clear_tour(run.mode, opts) and (opts.rarity_filter ~= "all" or opts.tour_dex or opts.tour_species))
        -- 工作奇波站点扫空时，按当前 stop_throws 复核本站全部 map_ids 的服务器状态：
        -- 1) 有 map_ids 的站点（含多点质心合站）：必须服务器确认全部 map_ids == 0 才走 1.0s 极速离站，防止漏掉同站仍在流式加载的另一组；
        -- 2) 无 map_ids 的站点（如首领站）：本站已有交互（stop_throws > 0）后扫空即可 1.0s 快速离站。
        local cur_mids = (run.mode == "work") and planner.node_map_ids(cur_stop_node) or {}
        if run.mode == "work" and world_state.scene_fully_settled() and #cur_mids > 0
          and (not run.stop_all_map_ids_zero) and runtime.elapsed >= (run.stop_cleared_next_check or 0) then
          run.stop_cleared_next_check = runtime.elapsed + 0.6
          local id_strs = {}
          for i = 1, #cur_mids do id_strs[i] = tostring(cur_mids[i]) end
          local raw_st = call_bridge(g, string.format("work_live_points(%d,%q)", world.id, table.concat(id_strs, ",")))
          local state_map = {}
          if type(raw_st) == "string" then
            for id_s, st_s in raw_st:gmatch("(%d+):(%-?%d+)") do
              local id_n = tonumber(id_s)
              if id_n then state_map[id_n] = tonumber(st_s) end
            end
          end
          local all_zero = true
          for _, mid in ipairs(cur_mids) do
            if state_map[mid] ~= 0 then all_zero = false; break end
          end
          run.stop_all_map_ids_zero = all_zero
        end
        local stop_cleared
        if run.mode == "work" and #cur_mids > 0 then
          stop_cleared = run.stop_all_map_ids_zero
        else
          stop_cleared = (run.stop_throws or 0) > 0
        end
        local early_ready = false
        if can_early_leave and world_state.scene_fully_settled() and (nearby_alive > 0 or stop_cleared) then
          if run.empty_confirm_since <= 0 then
            run.empty_confirm_since = runtime.elapsed
            run.empty_confirm_scans = 1
          else
            run.empty_confirm_scans = run.empty_confirm_scans + 1
          end
          local need_confirm = stop_cleared and WORK_CLEARED_LEAVE_SEC or EARLY_LEAVE_CONFIRM_SEC
          if run.empty_confirm_scans >= EARLY_LEAVE_MIN_SCANS
            and (runtime.elapsed - run.empty_confirm_since) >= need_confirm then
            early_ready = true
          end
        else
          run.empty_confirm_since = 0
          run.empty_confirm_scans = 0
        end

        if early_ready or runtime.elapsed >= run.stop_until then
          if run.stop_throws == 0 and #runtime.last_monsters > 0 and not early_ready then
            local samples = {}
            for i = 1, math.min(4, #runtime.last_monsters) do
              local m = runtime.last_monsters[i]
              samples[#samples + 1] = string.format("%s(pet=%d,d=%.1fm,c=%d,tc=%d,hp=%.0f/%.0f,try=%d)",
                tostring(m.name or ""), m.pet_id or 0, m.dist or 0,
                m.catchable and 1 or 0, m.table_catchable ~= false and 1 or 0,
                m.hp or 0, m.max_hp or 0, run.target_tries[m.uuid] or 0)
            end
            local cur_s = run.route[run.stop_idx]
            ctx.log(string.format("巡回诊断 · 本站未投卡离站 站点=%d/%d %s 周边活怪=%d [%s]",
              run.stop_idx, #run.route, cur_s and cur_s.name or "", #runtime.last_monsters, table.concat(samples, "; ")))
          end
          run.empty_confirm_since = 0
          run.empty_confirm_scans = 0
          run.stop_idx = run.stop_idx + 1
          run.phase = "travel"
        else
          run.wait_until = runtime.elapsed + 0.5
        end
      else
        run.note = "附近扫描中 · 暂无符合条件目标"
        run.wait_until = runtime.elapsed + 0.8
      end
    end
  end

  return { step_run = step_run }
end

return M
