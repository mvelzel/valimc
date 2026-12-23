data modify storage t:log l append value "tick"
execute if data storage t:log {arm:1b} run function t:arm
