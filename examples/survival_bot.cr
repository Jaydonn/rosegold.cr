require "../src/rosegold"

include Rosegold

# A small survival bot that demonstrates several Rosegold features:
#   * equipping tools from the inventory
#   * eating when hungry
#   * reconnecting after a disconnect
#   * walking to random nearby spots

HOST = ENV["ROSEGOLD_HOST"]? || "localhost"
PORT = (ENV["ROSEGOLD_PORT"]? || "25565").to_i

TOOLS = ["diamond_sword", "diamond_pickaxe", "diamond_axe", "diamond_shovel"]

def equip_best_tools(bot)
  TOOLS.each do |tool|
    if bot.inventory.pick(tool)
      Log.info { "Equipped #{tool}, durability #{bot.main_hand.durability}/#{bot.main_hand.max_durability}" }
      return
    end
  end
  Log.warn { "No preferred tool found in inventory" }
end

def do_work(bot)
  origin = bot.location

  while bot.connected?
    begin
      bot.eat! if bot.food < 18
    rescue ex
      Log.warn { "Eating failed: #{ex.message}" }
    end

    equip_best_tools bot

    target_x = origin.x + rand(-8..8)
    target_z = origin.z + rand(-8..8)

    begin
      bot.move_to target_x, target_z
      Log.info { "Arrived at #{bot.location}" }
    rescue ex
      Log.warn { "Movement failed: #{ex.message}" }
    end

    bot.wait_ticks 20
  end
end

loop do
  Log.info { "Connecting to #{HOST}:#{PORT}" }
  begin
    client = Client.new(HOST, PORT).join_game
    bot = Rosegold::Bot.new client
    do_work bot
    Log.info { "Disconnected: #{bot.disconnect_reason}" }
  rescue ex
    Log.error { "Session ended with error: #{ex.message}" }
  end

  Log.info { "Reconnecting in 10 seconds..." }
  sleep 10.seconds
end
