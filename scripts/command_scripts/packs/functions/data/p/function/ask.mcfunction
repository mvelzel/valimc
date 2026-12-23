execute if predicate p:pig run data modify storage t:log l append value "pig"
execute unless predicate p:pig run data modify storage t:log l append value "other"
execute if entity @s[predicate=!p:pig] run data modify storage t:log l append value "not pig"
execute if predicate p:both run return 3
