execute as @e[tag=many] run function t:one
execute as @e[tag=many] at @s run data modify storage t:log l append from entity @s NoGravity
data modify storage t:log l append value "end"
