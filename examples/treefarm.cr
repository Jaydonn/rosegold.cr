require "../src/rosegold"

include Rosegold

# Tree farm bot, ported from arthirob's JS Macros script (v1.7).
#
# Layout assumptions (same as the original):
#   - A compactor in the north wall with a lever on the furnace.
#   - An odd number of rows.
#   - All trees have the same spacing, all rows have the same spacing.
#   - The distance from the edge of the farm to the first tree equals the
#     distance between trees in a row.
#
# Run with the server address as the first argument:
#   crystal run examples/treefarm.cr -- play.example.net
class TreeFarmer
  # ---------- Farm geometry / configuration ----------
  LODESTONE_X = 5790
  LODESTONE_Z = 1918
  X_EAST      = 5781 # easternmost row
  X_WEST      = 5673 # westernmost row
  Z_NORTH     = 1794 # north limit
  Z_SOUTH     = 1916 # south limit

  FIRST_LEVEL     =   88 # Y of the first level
  FARM_LEVELS     =    2 # number of levels
  ROW_SPACE       =    4 # space between rows (X)
  TREE_SPACE      =    4 # space between trees in a row (Z)
  FIRST_TREE_DIST =    7 # distance from farm edge to the first tree
  LEVEL_SPACE     =    8 # vertical space between levels
  DUMP_SPOT       = 1853

  WOOD_TYPE = "oak"
  FOOD_TYPE = "cooked_porkchop"
  AXE_TYPE  = "diamond_axe"
  TOOL_TYPE = "diamond_hoe" # leaf-breaking tool

  LAG_TICK               =  4 # safety margin in ticks
  RUNNING_PAUSE          = 10 # ticks to pause when bumping into leaves
  DAMAGE_THRESHOLD       = 10
  SHEAR_DAMAGE_THRESHOLD = 10
  FAST_MODE              = true

  # Hotbar layout (0-indexed; rosegold's bot.hotbar_selection is 1-indexed).
  AXE_SLOT     = 0_u8 # hotbar 1
  SAPLING_SLOT = 1_u8 # hotbar 2
  FOOD_SLOT    = 2_u8 # hotbar 3
  SHEAR_SLOT   = 3_u8 # hotbar 4

  TO_DUMP = [
    "#{WOOD_TYPE}_log",
    "stripped_#{WOOD_TYPE}_log",
    "#{WOOD_TYPE}_leaves",
    "stick",
  ]

  SAPLING_ITEM = "#{WOOD_TYPE}_sapling"

  # Number of stacks of saplings needed to run a level.
  SAPLING_STACKS = (((X_EAST - X_WEST) // ROW_SPACE) * ((Z_SOUTH - Z_NORTH) // TREE_SPACE) // 64) + 2

  # ---------- Runtime state ----------
  getter bot : Bot
  property dir : Int32 = 1 # 1 = facing/heading north (-Z), 0 = south (+Z)
  property next_log : Int32 = 0
  property current_row : Int32 = 0
  property break_time : Int32 = 10
  property planted : Int32 = 0
  property? bool_farm_finished : Bool = false
  getter start_time : Time = Time.utc

  def initialize(@bot : Bot); end

  # ---------- Inventory helpers ----------

  # Move `item` into the given hotbar position (0..8). Mirrors the JS `equip()`.
  def equip(item : String, hotbar_idx : UInt8)
    target = bot.inventory.hotbar[hotbar_idx]
    return if target.matches?(item)

    source = bot.inventory.slots.find do |slot|
      slot.matches?(item) && slot.slot_number != target.slot_number
    end
    raise "No more #{item}" unless source

    bot.inventory.swap_hotbar(hotbar_idx, source.slot_number)
    bot.wait_tick
  end

  # Eat if hungry. bot.eat! handles the find-and-feed cycle on its own.
  def eat
    return if bot.food >= 16
    # Re-equip our preferred food on the food slot before letting bot.eat! pick.
    equip(FOOD_TYPE, FOOD_SLOT) rescue nil
    bot.eat!
  end

  # Place the item in `hotbar_idx`, then refill from the inventory if it ran out.
  def place_fill(hotbar_idx : UInt8)
    prev_selection = bot.hotbar_selection
    prev_item = bot.inventory.hotbar[hotbar_idx].name

    bot.hotbar_selection = (hotbar_idx + 1).to_u8
    bot.wait_tick
    bot.use_hand
    bot.wait_tick

    after = bot.inventory.hotbar[hotbar_idx]
    if after.name != prev_item || after.empty?
      # Tried to consume; refill from the rest of the inventory if possible.
      source = bot.inventory.slots.find do |slot|
        slot.matches?(prev_item) && slot.slot_number != after.slot_number
      end
      if source.nil?
        Log.info { "Out of materials (#{prev_item})" }
        raise "No more #{prev_item}"
      end
      bot.inventory.swap_hotbar(hotbar_idx, source.slot_number)
      bot.wait_tick
    end

    bot.hotbar_selection = prev_selection.to_u8
  end

  # ---------- Movement helpers ----------

  def look_at_center(x : Int, z : Int)
    bot.look_at(Vec3d.new(x.to_f + 0.5, bot.y + 1.5, z.to_f + 0.5))
  end

  def walk_to(x : Int, z : Int)
    bot.move_to(x, z, 60)
  end

  # ---------- Tool management ----------

  def disable_ctb
    bot.chat("/ctb")
    bot.wait_ticks(LAG_TICK)
  end

  def tool_check
    tool_switch if bot.inventory.hotbar[AXE_SLOT].durability < DAMAGE_THRESHOLD
  end

  # Equip the axe with the LOWEST remaining durability that's still usable.
  # Matches the JS `toolSwitch` (uses the most-damaged-but-still-usable tool first).
  def tool_switch
    candidates = bot.inventory.slots.select do |slot|
      slot.matches?(AXE_TYPE) && slot.durability >= DAMAGE_THRESHOLD
    end

    raise "No more axes to use" if candidates.empty?

    pick = candidates.min_by(&.durability)
    if pick.slot_number != bot.inventory.hotbar[AXE_SLOT].slot_number
      bot.inventory.swap_hotbar(AXE_SLOT, pick.slot_number)
      bot.wait_tick
    end

    # Estimate breaktime in ticks from the axe + Efficiency level.
    eff_bonus = 0
    eff_level = bot.inventory.hotbar[AXE_SLOT].enchantments["efficiency"]?.try(&.to_i) || 0
    eff_bonus = eff_level ** 2 + 1 if eff_level > 0
    damage_per_tick = (8 + eff_bonus) / 60.0
    @break_time = (1.0 / damage_per_tick).ceil.to_i + LAG_TICK
  end

  def shears_switch
    source = bot.inventory.slots.find(&.matches?(TOOL_TYPE))
    raise "Out of leaf tool (#{TOOL_TYPE})" unless source
    if source.slot_number != bot.inventory.hotbar[SHEAR_SLOT].slot_number
      bot.inventory.swap_hotbar(SHEAR_SLOT, source.slot_number)
      bot.wait_tick
    end
  end

  # ---------- Farming primitives ----------

  # At the dump spot: clear leaves above the water and dump anything in TO_DUMP.
  def dump_wood
    bot.look = Look.new(-160_f32, 40_f32)
    bot.start_digging
    bot.wait_ticks(30)
    bot.stop_digging

    TO_DUMP.each { |name| bot.inventory.throw_all_of(name) }
    bot.wait_tick
  end

  # Walk forward (along Z) breaking leaves until reaching the next log or
  # the next tree slot. Returns true if a tree (log) was found, false otherwise.
  def reach_log(z : Int) : Bool
    look_at_center(@current_row, z)

    # Use shears (or the leaf tool) so we cut leaves cheaply.
    if FAST_MODE
      bot.hotbar_selection = (SHEAR_SLOT + 1).to_u8
      bot.sprint(true)
      bot.wait_tick
      bot.sprint(false)
    else
      bot.hotbar_selection = (FOOD_SLOT + 1).to_u8 # neither tool nor sapling
    end

    # Towards-target sign: dir=1 (north) walks -Z, dir=0 (south) walks +Z.
    sign = (1 - 2 * @dir)
    target_z = z + sign

    bot.start_digging
    begin
      bot.move_to(@current_row, target_z, 60)
    rescue ex : Rosegold::Physics::MovementStuck
      # Stuck on a tree blocking the path - that's a tree to harvest.
      Log.debug { "reach_log stuck: #{ex.message}" }
    end
    bot.stop_digging
    bot.wait_tick

    # If we did not reach the centre of the target block, we ran into a log.
    (bot.z - target_z - 0.5).abs > 0.3
  end

  # When we cut into a leaf block but the durability didn't change, we hit a
  # log instead. Switch to the axe and break it. Up to 4 attempts.
  def sort_leaves
    original_damage = bot.inventory.hotbar[SHEAR_SLOT].damage
    leaf_try = 0

    while bot.inventory.hotbar[SHEAR_SLOT].damage == original_damage && leaf_try < 4
      bot.hotbar_selection = (SHEAR_SLOT + 1).to_u8
      bot.wait_ticks(2)
      bot.attack
      bot.wait_ticks(2)

      if bot.inventory.hotbar[SHEAR_SLOT].damage == original_damage
        bot.hotbar_selection = (AXE_SLOT + 1).to_u8
        bot.start_digging
        bot.wait_ticks(@break_time)
        bot.stop_digging
        bot.wait_tick
        leaf_try += 1
      end

      shears_switch if bot.inventory.hotbar[SHEAR_SLOT].name != TOOL_TYPE
    end
  end

  # True if our floor(position) along the relevant axis is not on top of `coord`.
  def not_under_log?(coord : Int, axis_x : Bool) : Bool
    if axis_x
      bot.x.floor.to_i != coord
    else
      bot.z.floor.to_i != coord
    end
  end

  # Break the two bottom logs, walk forward into the trunk, then mine upward
  # to clear the rest. Finally, plant a sapling in the freshly opened spot.
  def harvest_log(coord : Int, axis_x : Bool)
    if axis_x
      bot.look = Look.new(96_f32, 35_f32)
    else
      bot.look = Look.new((@dir * 180 + 6).to_f32, 35_f32)
    end

    bot.hotbar_selection = (AXE_SLOT + 1).to_u8
    bot.start_digging
    bot.wait_ticks(@break_time * 2 + LAG_TICK) # break the two bottom logs
    bot.stop_digging

    if axis_x
      bot.look = Look.new(90_f32, 35_f32)
    else
      bot.look = Look.new((@dir * 180).to_f32, 35_f32)
    end

    # Walk forward into the trunk; if we get stuck, swing for a few ticks to
    # break whatever is in front of us, then keep going.
    stuck = 0
    while not_under_log?(coord, axis_x)
      bot.wait_tick
      stuck += 1
      if stuck > 30
        stuck = 0
        bot.start_digging
        bot.wait_ticks(@break_time)
        bot.stop_digging
      end
    end

    # Mine upward to remove the remaining trunk.
    bot.look = Look.new((@dir * 180).to_f32, -90_f32)
    bot.start_digging
    bot.wait_ticks(@break_time * 2 + LAG_TICK)
    bot.stop_digging

    sort_leaves

    # Plant a sapling.
    bot.look = Look.new((@dir * 180).to_f32, 90_f32)
    bot.wait_ticks(LAG_TICK)
    place_fill(SAPLING_SLOT)
    bot.wait_ticks(LAG_TICK)
    @planted += 1

    tool_check if bot.inventory.hotbar[AXE_SLOT].durability < DAMAGE_THRESHOLD
  end

  # ---------- Line / level / farm orchestration ----------

  def line_finished?
    if @dir == 1
      @next_log == (Z_NORTH + (FIRST_TREE_DIST - TREE_SPACE))
    else
      @next_log == (Z_SOUTH - (FIRST_TREE_DIST - TREE_SPACE))
    end
  end

  def farm_finished?
    if bot.y == (FIRST_LEVEL + (FARM_LEVELS - 1) * LEVEL_SPACE)
      if bool_farm_finished?
        true
      else
        @bool_farm_finished = true
        false
      end
    else
      false
    end
  end

  # Walk into the lodestone area and shift-click saplings out of a chest.
  def refill_saplings
    bot.wait_ticks(10)
    bot.look_at(Vec3d.new(LODESTONE_X.to_f + 0.5, bot.y + 0.5, Z_NORTH.to_f + 1))
    bot.wait_ticks(LAG_TICK)

    bot.open_container do
      needed = SAPLING_STACKS - (bot.inventory.count(SAPLING_ITEM) // 64)
      if needed > 0
        bot.inventory.withdraw_at_least(needed * 64, SAPLING_ITEM)
      end
    end
    bot.wait_ticks(LAG_TICK)
  end

  def farm_line
    current_z = bot.z.floor.to_i

    if current_z == Z_NORTH || current_z == Z_SOUTH
      @next_log = current_z + FIRST_TREE_DIST * (1 - 2 * @dir)
    else
      @next_log = current_z + TREE_SPACE * (1 - 2 * @dir)
    end

    until line_finished?
      tree_present = reach_log(@next_log)
      if tree_present
        bot.wait_ticks(LAG_TICK) # let the world settle
        harvest_log(@next_log, false)
      else
        # No tree here: try to plant a sapling on the dirt.
        bot.look_at(Vec3d.new(@current_row.to_f + 0.5, bot.y, @next_log.to_f + 0.5))
        place_fill(SAPLING_SLOT)
      end

      dump_wood if @next_log == DUMP_SPOT

      @next_log += TREE_SPACE * (1 - 2 * @dir)
    end

    @next_log += (FIRST_TREE_DIST - TREE_SPACE) * (1 - 2 * @dir)
    reach_log(@next_log) # break leaves at the very last tree if needed
    eat
  end

  def farm_level(start_x : Int, _start_z : Int)
    @current_row = start_x
    while @current_row <= X_EAST
      farm_line
      @current_row += ROW_SPACE
      if @current_row <= X_EAST
        walk_to(@current_row, Z_SOUTH * (1 - @dir) + Z_NORTH * @dir)
      end
      @dir = (@dir + 1) % 2
    end
    Log.info { "Level finished!" }
    bot.chat("Level finished!")
  end

  def farm_main(start_x : Int, start_z : Int)
    cur_x = start_x
    cur_z = start_z

    until farm_finished?
      cur_x = bot.x.floor.to_i
      cur_z = bot.z.floor.to_i
      Log.info { "Starting level Y=#{bot.y.floor.to_i}" }
      bot.chat("Starting level #{bot.y.floor.to_i}")

      farm_level(cur_x, cur_z)

      walk_to(LODESTONE_X, LODESTONE_Z)
      bot.start_jump
      bot.wait_ticks(3)

      refill_saplings
      @dir = 1
      walk_to(X_WEST, Z_SOUTH)
    end
  end

  def finish
    seconds = (Time.utc - @start_time).total_seconds.to_i
    bot.chat("Farm finished. Chopped #{@planted} trees in " \
             "#{seconds // 60} minutes and #{seconds % 60} seconds. Logging out.")
    bot.chat("/logout")
  end

  # Entry point: validate position, prepare hotbar, then run the main loop.
  def start
    cur_x = bot.x.floor.to_i
    cur_z = bot.z.floor.to_i

    unless X_WEST <= cur_x && cur_x <= X_EAST && Z_NORTH <= cur_z && cur_z <= Z_SOUTH
      bot.chat("You are not in the farm, cannot proceed")
      return
    end

    bot.pitch = 0_f32 if cur_z == Z_NORTH
    bot.yaw = 0_f32 if cur_z == Z_NORTH
    bot.yaw = 180_f32 if cur_z == Z_SOUTH

    unless (cur_x - X_WEST) % ROW_SPACE == 0
      bot.chat("Please, start in a row")
      return
    end

    aligned_in_row = ((cur_z - Z_NORTH) % TREE_SPACE) == (FIRST_TREE_DIST % TREE_SPACE)
    unless aligned_in_row || cur_z == Z_NORTH || cur_z == Z_SOUTH
      bot.chat("Start in a tree spot or at the end of the line")
      return
    end

    # Yaw 0=south, 180=north → dir 0 / 1.
    @dir = (((bot.yaw + 450) // 180).to_i) % 2

    equip(SAPLING_ITEM, SAPLING_SLOT)
    tool_switch
    shears_switch
    disable_ctb
    equip(FOOD_TYPE, FOOD_SLOT)

    @start_time = Time.utc
    farm_main(cur_x, cur_z)
    finish
  end
end

# ---------- Entrypoint ----------

address = ARGV.first? || "localhost"
bot = Rosegold::Bot.join_game(address)
sleep 3.seconds

farmer = TreeFarmer.new(bot)
farmer.start
