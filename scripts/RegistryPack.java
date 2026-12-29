import com.google.gson.*;
import com.mojang.serialization.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.nbt.*;
import net.minecraft.resources.*;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.world.entity.variant.*;

/**
 * Registries out of data packs (VMC-008c1), by Mojang's own loading.
 *
 * `RegistryPack make DIR SEED`: a pack with elements of its own in every registry of FORMS,
 * vanilla's changed or hidden, and tags that hold them.
 *
 * `RegistryPack cases OUT SEED COUNT`: COUNT elements per registry, most of them spoilt in one
 * to three places; what a client is sent of each, or null where vanilla does not load it.
 *
 * `RegistryPack load DIR OUT`: what a server with the pack in DIR has: the registries it sends,
 * their tags, and the facts the other oracles write of vanilla's elements.
 */
public class RegistryPack {
  static final List<String> FORMS = List.of("chat_type", "trim_pattern", "trim_material", "wolf_variant",
      "wolf_sound_variant", "pig_variant", "pig_sound_variant", "frog_variant", "cat_variant", "cat_sound_variant",
      "cow_variant", "cow_sound_variant", "chicken_variant", "chicken_sound_variant", "zombie_nautilus_variant",
      "painting_variant", "sulfur_cube_archetype", "damage_type", "banner_pattern", "jukebox_song", "instrument",
      "test_environment", "test_instance", "decorated_pot_pattern", "enchantment", "world_clock", "timeline", "dimension_type",
      "dialog", "block_transformer", "worldgen/block_state_provider", "worldgen/biome");
  // Names whose order tells the file's from the element's.
  static final List<String> NAMES = List.of("t:a-b", "t:a_b", "t:a/b", "t:a.b", "t:a", "minecraft:0", "minecraft:zz", "a:zz");

  // Elements with what vanilla's files do not use.
  static final String[][] OWN = {
      {"dialog", "{'type':'notice','title':'N','body':{'type':'plain_message','contents':{'text':'x','bold':true},'width':1024},'pause':false,'after_action':'none'}"},
      {"dialog", "{'type':'minecraft:confirmation','title':{'text':'C','color':'red'},'external_title':'E','can_close_with_escape':false,'body':[{'type':'item','item':{'id':'stone','count':3},'description':'d','show_decorations':false,'width':20,'height':256},{'type':'plain_message','contents':['a','b']}],'inputs':[{'type':'boolean','key':'a','label':'A','initial':true,'on_true':'yes','on_false':'no'},{'type':'text','key':'b_1','label':'B','label_visible':false,'initial':'hey','max_length':3,'multiline':{'max_lines':3,'height':512}}],'yes':{'label':'Y','action':{'type':'run_command','command':'say hi'}},'no':{'label':'N','tooltip':'t','width':1,'action':{'type':'dynamic/run_command','template':'say $(a)'}}}"},
      {"dialog", "{'type':'multi_action','title':'M','inputs':[{'type':'number_range','key':'n','label':'N','start':1,'end':10.5,'step':0.5,'initial':2,'width':50,'label_format':'%s: %s'},{'type':'single_option','key':'o','label':'O','options':['one',{'id':'two','display':'Two','initial':true},{'id':'three'}]}],'actions':[{'label':'x','action':{'type':'open_url','url':'https://example.com'}},{'label':'y','action':{'type':'dynamic/custom','id':'t:c','additions':{'a':1,'b':[true,2.5]}}},{'label':'z','action':{'type':'custom','id':'t:d','payload':{'a':[1,2]}}},{'label':'w','action':{'type':'show_dialog','dialog':'server_links'}}],'exit_action':{'label':'q'},'columns':3,'after_action':'wait_for_response'}"},
      {"dialog", "{'type':'dialog_list','title':'L','dialogs':['server_links',{'type':'notice','title':'in'}],'columns':1,'button_width':9,'exit_action':{'label':'q','action':{'type':'copy_to_clipboard','value':'v'}}}"},
      {"dialog", "{'type':'dialog_list','title':'L','dialogs':'minecraft:quick_actions'}"},
      {"dialog", "{'type':'server_links','title':'S','columns':2,'button_width':150}"},
      {"block_transformer", "[{'block_state_provider':{'id':'stone'}},{'block_state_provider':'podzol_beneath_tree','sound':'block.stone.break','particle':'wax_on','disallowed_faces':['up','down'],'loot':'t:none','drop_strategy':'clicked_face','update_from_neighbors':false,'transform_type':'copper_chest','consume_on_use':false,'item_damage_per_use':3}]"},
      {"block_transformer", "[{'block_state_provider':{'type':'rule_based','fallback':{'id':'dirt'},'rules':[{'if_true':{'type':'matching_biomes','biomes':['badlands','desert']},'then':{'type':'random_block','blocks':'#wool'}}]},'sound':{'sound_id':'t:snap','range':4},'particle':'none','disallowed_faces':[],'consume_on_use':true,'item_damage_per_use':0}]"},
      {"worldgen/block_state_provider", "{'type':'weighted','entries':[{'data':'dirt','weight':2},{'data':{'id':'oak_log','properties':{'axis':'x'}},'weight':1}]}"},
      {"worldgen/block_state_provider", "{'id':'oak_stairs','properties':{'facing':'east','half':'top','nothing':'x'}}"},
      {"worldgen/block_state_provider", "{'type':'simple','state':'grass_block'}"},
      {"worldgen/block_state_provider", "{'type':'copy_properties','source':{'type':'rotated','state':{'id':'quartz_pillar'},'direction':'east'}}"},
      {"worldgen/block_state_provider", "{'type':'randomized_int','source':'cave_vines_body','property':'age','values':{'type':'uniform','min_inclusive':1,'max_inclusive':3}}"},
      {"worldgen/block_state_provider", "{'type':'dual_noise','variety':[1,3],'slow_noise':{'base_octave':-3,'octave_count':2,'amplitude_modifiers':[1,0.5]},'slow_scale':0.5,'seed':123456789012345,'noise':{'base_octave':0,'normalize':'legacy'},'scale':2,'states':['stone',{'id':'oak_log','properties':{'axis':'z'}}]}"},
      {"worldgen/block_state_provider", "{'type':'noise_threshold','seed':-5,'noise':{'base_octave':1,'base_amplitude':2,'normalize':false},'scale':0.01,'threshold':-0.5,'high_chance':0.25,'default_state':'poppy','low_states':['dandelion'],'high_states':['allium','cornflower']}"},
      {"chat_type", "{'chat':{'translation_key':'%s: %s','parameters':['sender','content','target'],'style':{'color':'#12aBcd','bold':true,'insertion':'x','hover_event':{'action':'show_text','value':'hi'}}},'narration':{'translation_key':'','parameters':[],'style':{}}}"},
      {"trim_pattern", "{'asset_id':'t:odd','description':'Odd','decal':true}"},
      {"trim_pattern", "{'asset_id':'odd','description':['a',{'text':'b','color':'red'}]}"},
      {"trim_material", "{'palette_id':'t:trim/odd','description':{'text':'Odd','color':'#0000fF','italic':false}}"},
      {"wolf_variant", "{'assets':{'wild':'t:w','tame':'t:t','angry':'t:a'},'baby_assets':{'wild':'w','tame':'t','angry':'a'},'spawn_conditions':[{'priority':3,'condition':{'type':'biome','biomes':['minecraft:plains','minecraft:desert']}},{'priority':-1}]}"},
      {"wolf_variant", "{'assets':{'wild':'t:w','tame':'t:t','angry':'t:a'},'baby_assets':{'wild':'w','tame':'t','angry':'a'},'spawn_conditions':[]}"},
      {"frog_variant", "{'asset_id':'t:f','spawn_conditions':[{'priority':1,'condition':{'type':'minecraft:biome','biomes':['minecraft:plains']}},{'priority':2,'condition':{'type':'minecraft:structure','structures':['minecraft:igloo','minecraft:mansion']}}]}"},
      {"cat_variant", "{'asset_id':'t:c','baby_asset_id':'t:b','spawn_conditions':[{'priority':4,'condition':{'type':'minecraft:structure','structures':'minecraft:igloo'}},{'priority':0,'condition':{'type':'moon_brightness','range':0.5}},{'priority':1,'condition':{'type':'moon_brightness','range':{'max':0.25}}},{'priority':1,'condition':{'type':'moon_brightness','range':{'min':0.25,'max':0.25}}},{'priority':1,'condition':{'type':'moon_brightness','range':{}}}]}"},
      {"pig_variant", "{'asset_id':'t:p','baby_asset_id':'t:b','model':'normal','spawn_conditions':[{'priority':9}]}"},
      {"cow_variant", "{'asset_id':'t:p','baby_asset_id':'t:b','model':'warm','spawn_conditions':[{'priority':1,'condition':{'type':'biome','biomes':'#is_forest'}}]}"},
      {"chicken_variant", "{'asset_id':'t:p','baby_asset_id':'t:b','model':'cold','spawn_conditions':[]}"},
      {"zombie_nautilus_variant", "{'asset_id':'t:p','spawn_conditions':[{'priority':0}]}"},
      {"cow_sound_variant", "{'ambient_sound':{'sound_id':'t:moo'},'hurt_sound':{'sound_id':'t:moo','range':12.5},'death_sound':{'sound_id':'t:moo','range':'far'},'step_sound':'entity.cow.step'}"},
      {"painting_variant", "{'asset_id':'t:wide','width':16,'height':1}"},
      {"painting_variant", "{'asset_id':'t:tall','width':1,'height':16,'title':'Tall','author':{'text':'','extra':['x']}}"},
      {"sulfur_cube_archetype", "{'items':['stone','minecraft:dirt'],'attribute_modifiers':[],'contact_damage':{'damage_type':'t:a','amount':{'type':'uniform','min_inclusive':1,'max_exclusive':3},'attribute_to_source':true},'knockback_modifiers':{'horizontal_power':0.1,'vertical_power':0},'sound_settings':{'hit_sound':{'sound_id':'t:hit','range':7},'push_sound':'block.stone.hit','push_sound_impulse_threshold':0.3,'push_sound_cooldown':0.7}}"},
      {"sulfur_cube_archetype", "{'items':'minecraft:cake','buoyant':false,'attribute_modifiers':[{'attribute':'scale','id':'t:big','amount':1.1,'operation':'add_multiplied_base'}],'explosion':{'power':0,'causes_fire':true,'fuse':1},'contact_damage':{'damage_type':'minecraft:cactus','amount':{'type':'minecraft:clamped_normal','mean':2,'deviation':1,'min':0,'max':4},'attribute_to_source':false},'knockback_modifiers':{'horizontal_power':1,'vertical_power':-1},'sound_settings':{'hit_sound':'block.stone.hit','push_sound':'block.stone.hit','push_sound_impulse_threshold':1,'push_sound_cooldown':1}}"},
      {"sulfur_cube_archetype", "{'items':[],'attribute_modifiers':[],'contact_damage':{'damage_type':'cactus','amount':{'type':'trapezoid','min':1,'max':5,'plateau':2},'attribute_to_source':false},'knockback_modifiers':{'horizontal_power':1,'vertical_power':-1},'sound_settings':{'hit_sound':'block.stone.hit','push_sound':'block.stone.hit','push_sound_impulse_threshold':1,'push_sound_cooldown':1}}"},
      {"damage_type", "{'message_id':'t.zap','scaling':'never','exhaustion':0.3,'effects':'freezing'}"},
      {"damage_type", "{'message_id':'','scaling':'always','exhaustion':-1,'effects':'thorns','death_message_type':'intentional_game_design'}"},
      {"damage_type", "{'message_id':'fell','scaling':'when_caused_by_living_non_player','exhaustion':0,'effects':'hurt','death_message_type':'fall_variants'}"},
      {"banner_pattern", "{'asset_id':'t:b','translation_key':'block.t.b'}"},
      {"jukebox_song", "{'sound_event':{'sound_id':'t:song','range':64},'description':'Song','length_in_seconds':12.34,'comparator_output':0}"},
      {"jukebox_song", "{'sound_event':'music_disc.cat','description':{'translate':'x','with':[1,true,'y']},'length_in_seconds':0.01,'comparator_output':15}"},
      {"instrument", "{'sound_event':{'sound_id':'t:horn'},'use_duration':0,'range':0.5,'durability_damage':3,'description':'Horn'}"},
      {"instrument", "{'sound_event':'t:nowhere','use_duration':1,'range':16,'description':'Horn'}"},
      {"instrument", "{'sound_event':'item.goat_horn.sound.0','use_duration':1.33,'range':16,'durability_damage':0,'description':'Horn'}"},
      {"test_environment", "{'type':'all_of','definitions':['default',{'type':'weather','weather':'thunder'},{'type':'clock_time','clock':'overworld','time':6000},{'type':'difficulty','difficulty':'hard'},{'type':'function','setup':'t:f'},{'type':'timeline_attributes','timelines':['minecraft:day']},{'type':'game_rules','rules':{'minecraft:keep_inventory':true,'random_tick_speed':7}}]}"},
      {"test_environment", "{'type':'function'}"},
      {"test_instance", "{'type':'block_based','environment':{'type':'weather','weather':'clear'},'dimension':'the_nether','structure':'t:s','max_ticks':9,'rotation':'180','manual_only':true,'max_attempts':2,'required_successes':2,'sky_access':true,'padding':128}"},
      {"test_instance", "{'type':'block_based','environment':'default','structure':'t:s','max_ticks':9,'setup_ticks':0,'required':true,'rotation':'none','max_attempts':1,'padding':0}"},
      {"decorated_pot_pattern", "{'asset_id':'t:pot'}"},
      {"world_clock", "{'any':1}"},
      {"timeline", "{'clock':'the_end','tracks':{'gameplay/fast_lava':{'keyframes':[{'ticks':0,'value':true}]},'minecraft:gameplay/sky_light_level':{'modifier':'alpha_blend','ease':{'cubic_bezier':[0.25,-1,0.75,2]},'keyframes':[{'ticks':0,'value':3},{'ticks':40,'value':{'value':9,'alpha':0.5}},{'ticks':40,'value':{'value':9,'alpha':1}},{'ticks':90,'value':{'value':1}}]},'visual/sky_color':{'modifier':'blend_to_gray','ease':'in_out_elastic','keyframes':[{'ticks':1,'value':{'brightness':0.5,'factor':1}},{'ticks':1,'value':{'brightness':0,'factor':0.1}}]},'visual/fog_color':{'modifier':'alpha_blend','keyframes':[{'ticks':3,'value':'#80AbcDef'}]},'visual/cloud_color':{'modifier':'multiply','ease':'constant','keyframes':[{'ticks':3,'value':[0.1,0.5,1,0.25]},{'ticks':4,'value':-2}]}},'time_markers':{'t:late':90000}}"},
      {"timeline", "{'clock':'overworld','period_ticks':100,'tracks':{'gameplay/villager_activity':{'keyframes':[{'ticks':0,'value':'panic'},{'ticks':100,'value':'minecraft:ride'}]},'visual/moon_phase':{'modifier':'override','keyframes':[{'ticks':50,'value':'new_moon'}]},'gameplay/eyeblossom_open':{'keyframes':[{'ticks':5,'value':'default'},{'ticks':6,'value':'true'},{'ticks':7,'value':false}]},'visual/sky_light_color':{'modifier':'add','keyframes':[{'ticks':5,'value':16777215},{'ticks':6,'value':[0.2,0.3,0.4]}]},'visual/cloud_color':{'modifier':'subtract','keyframes':[{'ticks':5,'value':'#000001'}]},'visual/sun_angle':{'modifier':'minimum','ease':'out_bounce','keyframes':[{'ticks':0,'value':-300.5}]},'gameplay/monsters_burn':{'modifier':'xnor','keyframes':[{'ticks':0,'value':true},{'ticks':10,'value':false}]}},'time_markers':{'t:noon':{'ticks':50,'show_in_commands':true},'t:zero':{'ticks':0},'t:end':{'ticks':99,'show_in_commands':false}}}"},
      {"timeline", "{'clock':'minecraft:overworld','period_ticks':7,'tracks':{},'time_markers':{}}"},
      {"timeline", "{'clock':'overworld','period_ticks':24000,'tracks':{'visual/ambient_particles':{'modifier':'append','keyframes':[{'ticks':0,'value':[{'particle':{'type':'ash'},'probability':0.5},{'particle':{'type':'dust','color':255,'scale':1},'probability':0}]}]},'visual/default_dripstone_particle':{'keyframes':[{'ticks':0,'value':{'type':'flame'}}]},'audio/background_music':{'keyframes':[{'ticks':0,'value':{'default':{'sound':'music.end','min_delay':0,'max_delay':1,'replace_current_music':false}}},{'ticks':9,'value':{}}]},'audio/ambient_sounds':{'keyframes':[{'ticks':0,'value':{'loop':'ambient.cave','additions':[{'sound':{'sound_id':'t:x','range':3},'tick_chance':0.1}]}},{'ticks':3,'value':{'mood':{'sound':'ambient.cave','tick_delay':-1,'block_search_extent':0,'offset':2},'additions':[]}}]},'gameplay/bed_rule':{'keyframes':[{'ticks':0,'value':{'can_sleep':'always','can_set_spawn':'never','destroy_on_use':false,'destroy_on_leave':true,'error_message':'No'}}]},'gameplay/natural_mob_spawns':{'modifier':'overlay','keyframes':[{'ticks':0,'value':{'spawns_by_category':{'monster':[{'type':'zombie','weight':3,'count':2},{'type':'arrow','weight':1,'count':{'type':'uniform','min_inclusive':1,'max_inclusive':3}},{'type':'nothing','weight':1,'count':1}],'misc':[]},'spawn_costs':{'minecraft:ghast':{'energy_budget':0.5,'charge':1}}}},{'ticks':9000,'value':{'spawns_by_category':{'creature':[{'type':'cow','weight':3,'count':2}],'misc':[]},'spawn_costs':{'cow':{'energy_budget':0.1,'charge':2}}}},{'ticks':16000,'value':{'spawns_by_category':{},'spawn_costs':{}}}]}}}"},
      {"dimension_type", "{'has_skylight':true,'has_ceiling':false,'has_ender_dragon_fight':false,'coordinate_scale':0.5,'min_y':-2032,'height':4064,'logical_height':0,'infiniburn':['stone','minecraft:dirt'],'ambient_light':-3,'monster_spawn_light_level':{'type':'weighted_list','distribution':[{'data':3,'weight':1},{'data':{'type':'clamped','source':{'type':'uniform','min_inclusive':-5,'max_inclusive':90},'min_inclusive':1,'max_inclusive':15},'weight':2}]},'monster_spawn_block_light_limit':15,'skybox':'overworld','cardinal_light':'default','attributes':{},'timelines':[]}"},
      {"dimension_type", "{'has_fixed_time':false,'has_skylight':false,'has_ceiling':true,'has_ender_dragon_fight':true,'coordinate_scale':30000000,'min_y':16,'height':16,'logical_height':16,'infiniburn':[],'ambient_light':1,'monster_spawn_light_level':0,'monster_spawn_block_light_limit':0,'skybox':'end','cardinal_light':'nether','attributes':{'gameplay/turtle_egg_hatch_chance':{'modifier':'override','argument':1},'gameplay/creature_world_gen_spawn_probability':0.9999999,'visual/fog_end_distance':0,'visual/star_brightness':{'modifier':'add','argument':-7},'gameplay/can_start_raid':{'modifier':'nor','argument':false}},'timelines':['day','minecraft:moon'],'default_clock':'the_end'}"},
      {"dimension_type", "{'has_fixed_time':true,'has_skylight':true,'has_ceiling':true,'has_ender_dragon_fight':false,'coordinate_scale':1,'min_y':0,'height':256,'logical_height':128,'infiniburn':'bedrock','ambient_light':0,'monster_spawn_light_level':{'type':'trapezoid','min':0,'max':9,'plateau':3},'monster_spawn_block_light_limit':3,'attributes':{'gameplay/creaking_active':true,'gameplay/bees_stay_in_hive':true,'visual/sky_light_factor':{'modifier':'maximum','argument':4}},'timelines':'early_game'}"},
      {"worldgen/biome", "{'has_precipitation':true,'temperature':-0.5,'temperature_modifier':'frozen','downfall':1,'attributes':{'visual/sky_color':'#102030','visual/fog_end_distance':{'modifier':'multiply','argument':0.5},'gameplay/natural_mob_spawns':{'modifier':'override','argument':{'spawn_costs':{'zombie':{'energy_budget':0.5,'charge':0.7}},'spawns_by_category':{'monster':[{'type':'zombie','count':{'type':'uniform','min_inclusive':1,'max_inclusive':3},'weight':5}]}}},'gameplay/increased_fire_burnout':true,'gameplay/snow_golem_melts':true},'effects':{'water_color':'#ff0080','foliage_color':1234,'dry_foliage_color':[1,0,0.5],'grass_color':'#000000','grass_color_modifier':'swamp'},'carvers':['cave','minecraft:canyon'],'features':[[],['ore_dirt','minecraft:ore_gravel'],[]]}"},
      {"worldgen/biome", "{'has_precipitation':false,'temperature':2,'downfall':0,'attributes':{},'effects':{'water_color':4159204,'grass_color_modifier':'dark_forest'},'carvers':'nether_cave','features':[]}"},
      {"worldgen/biome", "{'has_precipitation':true,'temperature':0.15,'temperature_modifier':'none','downfall':0.4,'effects':{'water_color':0,'grass_color_modifier':'none'},'carvers':[],'features':['ore_coal_upper']}"},
      // A number that is no kind of its own here.
      {"enchantment", "{'description':'I','supported_items':'stick','weight':1,'max_level':1,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['head'],'effects':{'damage':[{'effect':{'type':'add','value':{'type':'constant','value':0.75}}}]}}"},
      {"enchantment", "{'description':'A','supported_items':'#enchantable/armor','primary_items':['iron_chestplate','minecraft:diamond_boots'],'weight':1024,'max_level':255,'min_cost':{'base':-3,'per_level_above_first':0},'max_cost':{'base':5,'per_level_above_first':7},'anvil_cost':0,'slots':['any'],'exclusive_set':'#exclusive_set/armor','effects':{'damage_protection':[{'effect':{'type':'add','value':{'type':'lookup','values':[1,2.5],'fallback':{'type':'exponent','base':1.5,'power':{'type':'levels_squared','added':-6}}}}},{'effect':{'type':'multiply','factor':{'type':'clamped','value':{'type':'linear','base':0.5,'per_level_above_first':0.4},'min':0.1,'max':1.2}},'requirements':{'type':'damage_source_properties','predicate':{'is_direct':true}}}],'damage_immunity':[{'effect':{},'requirements':{'type':'any_of','terms':[{'type':'damage_source_properties','predicate':{'tags':[{'id':'#is_fire','expected':true}]}},{'type':'inverted','term':{'type':'entity_properties','entity':'this','predicate':{'flags':{'is_on_ground':false}}}}]}}],'armor_effectiveness':[{'effect':{'type':'set','value':0.75}}]}}"},
      {"enchantment", "{'description':{'text':'B','color':'red'},'supported_items':'mace','weight':3,'max_level':4,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['mainhand','offhand'],'effects':{'damage':[{'effect':{'type':'all_of','effects':[{'type':'multiply','factor':1.25},{'type':'add','value':{'type':'fraction','numerator':{'type':'linear','base':3,'per_level_above_first':1},'denominator':2}},{'type':'exponential','base':{'type':'linear','base':1.1,'per_level_above_first':0.1},'exponent':0.5}]}}],'knockback':[{'effect':{'type':'add','value':1.5},'requirements':{'type':'random_chance','chance':0.5}},{'effect':{'type':'remove_binomial','chance':0.4},'requirements':{'type':'random_chance','chance':{'type':'enchantment_level','amount':{'type':'linear','base':0.2,'per_level_above_first':0.3}}}}],'smash_damage_per_fallen_block':[{'effect':{'type':'set','value':2}}],'mob_experience':[{'effect':{'type':'multiply','factor':3}}],'block_experience':[{'effect':{'type':'add','value':2},'requirements':{'type':'match_tool','predicate':{'items':'mace'}}}],'item_damage':[{'effect':{'type':'multiply','factor':2}},{'effect':{'type':'remove_binomial','chance':{'type':'linear','base':0.1,'per_level_above_first':0.2}}}]}}"},
      {"enchantment", "{'description':'C','supported_items':['bow','crossbow','trident','fishing_rod'],'weight':3,'max_level':2,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['hand'],'exclusive_set':['power','minecraft:punch'],'effects':{'ammo_use':[{'effect':{'type':'multiply','factor':2}}],'projectile_piercing':[{'effect':{'type':'add','value':2}}],'projectile_spread':[{'effect':{'type':'add','value':4.5}}],'projectile_count':[{'effect':{'type':'add','value':1}}],'trident_return_acceleration':[{'effect':{'type':'add','value':1}}],'fishing_time_reduction':[{'effect':{'type':'add','value':3}}],'fishing_luck_bonus':[{'effect':{'type':'add','value':3}}],'repair_with_xp':[{'effect':{'type':'multiply','factor':3}}],'crossbow_charge_time':{'type':'multiply','factor':0.5},'trident_spin_attack_strength':{'type':'add','value':{'type':'linear','base':2,'per_level_above_first':1}},'crossbow_charging_sounds':[{'start':'item.crossbow.quick_charge_1'},{'start':{'sound_id':'t:s','range':3},'mid':'item.crossbow.quick_charge_1','end':'item.crossbow.quick_charge_1'}],'trident_sound':['item.trident.riptide_1',{'sound_id':'t:x'}],'equipment_drops':[{'enchanted':'victim','effect':{'type':'set','value':1}}],'prevent_equipment_drop':{},'prevent_armor_change':{}}}"},
      {"enchantment", "{'description':'D','supported_items':[],'weight':1,'max_level':3,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['armor','body','saddle'],'effects':{'attributes':[{'id':'t:a','attribute':'max_health','amount':{'type':'linear','base':2,'per_level_above_first':2},'operation':'add_value'},{'id':'b','attribute':'minecraft:scale','amount':-0.5,'operation':'add_multiplied_total'}],'location_changed':[{'effect':{'type':'attribute','id':'t:l','attribute':'movement_speed','amount':0.5,'operation':'add_multiplied_base'},'requirements':{'type':'enchantment_active_check','active':false}},{'effect':{'type':'replace_block','block_state':'flower_plain','offset':[0,-1,0],'trigger_game_event':'block_place'}},{'effect':{'type':'set_block_properties','properties':{'lit':'true'},'offset':[0,1,0]}}],'tick':[{'effect':{'type':'spawn_particles','particle':{'type':'dust','color':[1,0,0.5],'scale':1},'horizontal_position':{'type':'in_bounding_box','scale':0.5},'vertical_position':{'type':'entity_position','offset':0.1},'horizontal_velocity':{'movement_scale':-0.2},'vertical_velocity':{'base':{'type':'uniform','min_inclusive':0,'max_exclusive':0.1}},'speed':{'type':'trapezoid','min':0,'max':3,'plateau':1}}},{'effect':{'type':'run_function','function':'t:f'},'requirements':{'type':'entity_properties','entity':'this','predicate':{'periodic_tick':20}}}]}}"},
      {"enchantment", "{'description':'E','supported_items':'#swords','weight':1,'max_level':3,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['mainhand'],'effects':{'post_attack':[{'enchanted':'attacker','affected':'victim','effect':{'type':'all_of','effects':[{'type':'apply_mob_effect','to_apply':['poison','minecraft:wither'],'min_duration':2,'max_duration':4,'min_amplifier':0,'max_amplifier':2},{'type':'damage_entity','min_damage':1,'max_damage':3,'damage_type':'magic'},{'type':'ignite','duration':{'type':'linear','base':1,'per_level_above_first':2}},{'type':'play_sound','sound':['block.anvil.land',{'sound_id':'t:y'}],'volume':{'type':'uniform','min_inclusive':0.5,'max_exclusive':1},'pitch':{'type':'clamped_normal','mean':1,'deviation':0.1,'min':0.5,'max':1.5}},{'type':'summon_entity','entity':'lightning_bolt','join_team':true}]}},{'enchanted':'victim','affected':'damaging_entity','effect':{'type':'explode','radius':2,'block_interaction':'none','small_particle':{'type':'explosion'},'large_particle':{'type':'explosion_emitter'},'sound':'entity.generic.explode','damage_type':'explosion','attribute_to_user':true,'create_fire':true,'offset':[0,0.5,0],'block_particles':[{'particle':{'type':'poof'},'weight':2},{'particle':{'type':'smoke'},'scaling':0.5,'speed':2,'weight':1}]}},{'enchanted':'victim','affected':'attacker','effect':{'type':'change_item_damage','amount':2}}],'post_piercing_attack':[{'effect':{'type':'apply_impulse','direction':[0,0.5,1],'coordinate_scale':[1,0,1],'magnitude':{'type':'linear','base':1,'per_level_above_first':1}}},{'effect':{'type':'apply_exhaustion','amount':2}}],'hit_block':[{'effect':{'type':'replace_disk','radius':2,'height':1,'block_state':{'type':'weighted','entries':[{'data':{'id':'stone'},'weight':1},{'data':{'id':'minecraft:oak_log','properties':{'axis':'x'}},'weight':2}]},'predicate':{'type':'all_of','predicates':[{'type':'replaceable'},{'type':'not','predicate':{'type':'has_sturdy_face','direction':'up'}}]}},'requirements':{'type':'match_block','block':'stone'}}],'projectile_spawned':[{'effect':{'type':'ignite','duration':3}}]}}"},
      {"enchantment", "{'description':'F','supported_items':'#t_none','weight':1,'max_level':3,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':[]}"},
      {"enchantment", "{'description':'G','supported_items':'stick','weight':1,'max_level':1,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['head'],'effects':{'damage_protection':[{'effect':{'type':'add','value':4},'requirements':{'type':'match_tool','predicate':{}}}]}}"},
      {"enchantment", "{'description':'H','supported_items':'stick','weight':1,'max_level':1,'min_cost':{'base':1,'per_level_above_first':1},'max_cost':{'base':9,'per_level_above_first':1},'anvil_cost':7,'slots':['head'],'effects':{'damage_protection':[{'effect':{'type':'add','value':4},'requirements':{'type':'all_of','terms':[{'type':'entity_properties','entity':'attacker','predicate':{'entity_type':'zombie','equipment':{'mainhand':{'items':'iron_sword','count':{'min':1}}}}},{'type':'location_check','offsetY':-1,'predicate':{'block':{'blocks':['stone','dirt']},'position':{'y':{'min':0}}}},{'type':'weather_check','raining':true}]}}]}}"},
  };

  static JsonElement json(String text) { return JsonParser.parseString(text.replace('\'', '"')); }

  /** Vanilla's elements of `registry` as its files have them. */
  static Map<String, JsonElement> files(String registry) throws Exception {
    var out = new TreeMap<String, JsonElement>();
    try (var jar = FileSystems.newFileSystem(TagPack.serverJar())) {
      var dir = jar.getPath("data/minecraft").resolve(registry);
      try (var walk = Files.walk(dir)) {
        for (var p : walk.filter(p -> p.toString().endsWith(".json")).toList())
          out.put(dir.relativize(p).toString().replace(".json", ""), JsonParser.parseString(Files.readString(p)));
      }
    }
    return out;
  }
  static List<JsonElement> seeds(String registry) throws Exception {
    var out = new ArrayList<JsonElement>(files(registry).values());
    // As many of the own as of vanilla's, so that rare fields are not rare here.
    var own = new ArrayList<JsonElement>();
    for (var row : OWN) if (row[0].equals(registry)) own.add(json(row[1]));
    int vanilla = out.size();
    for (int i = 0; !own.isEmpty() && i < Math.max(vanilla, own.size()); i++) out.add(own.get(i % own.size()));
    return out;
  }

  // ---- make ----

  static void make(Path pack, long seed) throws Exception {
    var random = new Random(seed); var tags = new TreeMap<String, List<String>>();
    var ops = access(List.of()).createSerializationContext(JsonOps.INSTANCE);
    for (var registry : FORMS) {
      var texts = new ArrayList<JsonElement>();
      var seeds = seeds(registry); var codec = codec(registry);
      for (var row : OWN) if (row[0].equals(registry) && !row[1].contains("t:nowhere")
          && (!registry.equals("enchantment") || codec.parse(ops, json(row[1])).result().isPresent())) texts.add(json(row[1]));
      // Vanilla's, changed in ways that vanilla still loads.
      while (texts.size() < NAMES.size() + 1) {
        var spoilt = JsonParser.parseString(spoil(seeds, random).toString());
        if (codec.parse(ops, spoilt).result().isPresent()) texts.add(spoilt);
      }
      // No two timelines may mark the same time of a clock.
      if (registry.equals("timeline")) for (int i = 0; i < texts.size(); i++) if (texts.get(i).getAsJsonObject().get("time_markers") instanceof JsonObject marks) {
        var own = new JsonObject(); for (var mark : marks.entrySet()) own.add(mark.getKey().replaceAll("^(.*:)?", "t" + i + ":"), mark.getValue());
        texts.get(i).getAsJsonObject().add("time_markers", own);
      }
      for (int i = 0; i < NAMES.size(); i++) write(pack, registry, NAMES.get(i), texts.get(i));
      var vanilla = new ArrayList<>(files(registry).keySet());
      if (vanilla.size() > 1) write(pack, registry, "minecraft:" + vanilla.get(random.nextInt(vanilla.size())), texts.get(NAMES.size()));
      tags.put(registry, NAMES);
    }
    for (var row : List.of("painting_variant/placeable", "instrument/goat_horns", "instrument/regular_goat_horns", "banner_pattern/no_item_required",
        "damage_type/bypasses_armor", "damage_type/is_fire", "damage_type/no_knockback", "damage_type/t_own", "timeline/in_overworld", "dialog/pause_screen_additions", "dialog/quick_actions", "enchantment/in_enchanting_table", "enchantment/exclusive_set/armor")) {
      var values = new JsonArray(); var own = new ArrayList<>(NAMES); Collections.shuffle(own, random);
      own.subList(0, 4).forEach(values::add);
      var tag = new JsonObject(); tag.add("values", values);
      var file = pack.resolve("data/minecraft/tags/" + row + ".json"); Files.createDirectories(file.getParent()); Files.writeString(file, tag.toString());
    }
    Files.writeString(pack.resolve("pack.mcmeta"), "{\"pack\":{\"description\":\"registries\",\"min_format\":121,\"max_format\":121},"
        + "\"filter\":{\"block\":[{\"namespace\":\"minecraft\",\"path\":\"(cat_variant/red|cow_sound_variant/moody|painting_variant/(water|fire))\\\\.json\"}]}}");
  }
  static void write(Path pack, String registry, String name, JsonElement element) throws Exception {
    var id = Identifier.parse(name);
    var file = pack.resolve("data/" + id.getNamespace() + "/" + registry + "/" + id.getPath() + ".json");
    Files.createDirectories(file.getParent()); Files.writeString(file, element.toString());
  }

  // ---- cases ----

  static final String[] VALUES = {"true", "false", "0", "1", "-1", "2.5", "16", "17", "128", "129", "300", "5000000000", "1e39", "-0.0", "0.1", "'x'", "''",
      "'minecraft:foo'", "'Upper'", "'a:b:c'", "'minecraft:plains'", "'#minecraft:is_forest'", "'#minecraft:nothing'", "'minecraft:stone'", "'none'", "'180'",
      "'red'", "null", "[]", "{}", "['minecraft:plains']", "[1]", "{'text':'x'}", "{'sound_id':'t:x'}", "{'sound_id':'t:x','range':3}", "{'sound_id':'t:x','range':true}",
      "{'sound_id':'T'}", "{'min':1}", "{'min':2,'max':1}", "{'type':'uniform','min_inclusive':3,'max_exclusive':3}", "{'type':'constant','value':2}",
      "{'type':'uniform','min_inclusive':-3,'max_exclusive':3}", "{'type':'trapezoid','min':0,'max':1,'plateau':2}", "{'type':'nothing'}", "'thunder'", "'warm'", "'cold'"};

  static JsonElement spoil(List<JsonElement> seeds, Random random) {
    var root = new JsonArray(); root.add(seeds.get(random.nextInt(seeds.size())).deepCopy());
    for (int n = random.nextInt(4); n > 0; n--) {
      var spots = new ArrayList<Object[]>(); spots(root, spots);
      var spot = spots.get(random.nextInt(spots.size()));
      var old = get(spot); JsonElement put;
      switch (random.nextInt(8)) {
        case 0 -> put = null;
        case 1 -> { var list = new JsonArray(); list.add(old); put = list; }
        case 2 -> put = old.isJsonArray() && !old.getAsJsonArray().isEmpty() ? old.getAsJsonArray().get(0) : old;
        case 3 -> { // What stands at another place, here or in another element.
          var other = new JsonArray(); other.add(seeds.get(random.nextInt(seeds.size())).deepCopy());
          var there = new ArrayList<Object[]>(); spots(other, there); put = get(there.get(random.nextInt(there.size())));
        }
        case 4 -> put = old.isJsonPrimitive() && old.getAsJsonPrimitive().isString() ? new JsonPrimitive(old.getAsString().replace("minecraft:", "")) : old;
        case 5 -> put = old.isJsonPrimitive() && old.getAsJsonPrimitive().isNumber() ? new JsonPrimitive(old.getAsDouble() * (random.nextInt(5) - 1)) : old;
        default -> put = JsonParser.parseString(VALUES[random.nextInt(VALUES.length)].replace('\'', '"'));
      }
      if (spot[0] == root && put == null) continue;
      if (spot[0] instanceof JsonObject o) { if (put == null) o.remove((String) spot[1]); else o.add((String) spot[1], put.deepCopy()); }
      else { var a = (JsonArray) spot[0]; if (put == null) a.remove((int) spot[1]); else a.set((int) spot[1], put.deepCopy()); }
    }
    return root.get(0);
  }
  static JsonElement get(Object[] spot) { return spot[0] instanceof JsonObject o ? o.get((String) spot[1]) : ((JsonArray) spot[0]).get((int) spot[1]); }
  static void spots(JsonElement in, List<Object[]> out) {
    if (in instanceof JsonObject o) for (var key : o.keySet()) { out.add(new Object[]{o, key}); spots(o.get(key), out); }
    if (in instanceof JsonArray a) for (int i = 0; i < a.size(); i++) { out.add(new Object[]{a, i}); spots(a.get(i), out); }
  }

  static void cases(Path out, long seed, int count) throws Exception {
    var registries = access(List.of()); var random = new Random(seed);
    var from = registries.createSerializationContext(JsonOps.INSTANCE); var to = registries.createSerializationContext(NbtOps.INSTANCE);
    var all = new JsonObject(); int loaded = 0;
    for (var registry : FORMS) {
      var rows = new JsonArray(); var seeds = seeds(registry); var network = network(registry);
      for (int i = 0; i < count; i++) {
        // As a file is read, whose numbers are kept as they are written.
        var json = JsonParser.parseString(spoil(seeds, random).toString()); var row = new JsonArray(); row.add(json);
        var read = codec(registry).parse(from, json).result(); if (read.isPresent()) loaded++;
        row.add(read.<JsonElement>map(value -> new JsonPrimitive(hex((Tag) network.encodeStart(to, value).getOrThrow()))).orElse(JsonNull.INSTANCE));
        rows.add(row);
      }
      all.add("minecraft:" + registry, rows);
    }
    Files.writeString(out, new GsonBuilder().serializeNulls().create().toJson(all));
    System.out.println("PASS: " + count * FORMS.size() + " elements, vanilla loads " + loaded);
  }

  // ---- verify ----

  /** What a client reads of the enchantments `ours`, in the order of the cases, is what it reads of vanilla's. */
  static void verify(Path cases, Path ours) throws Exception {
    var ops = access(List.of()).createSerializationContext(NbtOps.INSTANCE); var codec = network("enchantment"); int wrong = 0, n = 0;
    var rows = JsonParser.parseString(Files.readString(cases)).getAsJsonObject().getAsJsonArray("minecraft:enchantment");
    var sent = JsonParser.parseString(Files.readString(ours)).getAsJsonArray();
    for (int i = 0; i < rows.size(); i++) {
      if (sent.get(i).isJsonNull()) continue;
      n++;
      var theirs = tag(rows.get(i).getAsJsonArray().get(1).getAsString());
      var read = codec.parse(ops, tag(sent.get(i).getAsString())).flatMap(value -> codec.encodeStart(ops, value));
      if (read.result().filter(theirs::equals).isEmpty() && wrong++ < 9) System.out.println(rows.get(i).getAsJsonArray().get(0) + "\n  vanilla " + theirs + "\n  ours    " + read);
    }
    if (wrong > 0) throw new AssertionError(wrong + " enchantments differ");
    System.out.println("PASS: " + n + " enchantments as a client reads them");
  }
  static Tag tag(String hex) {
    return new net.minecraft.network.FriendlyByteBuf(io.netty.buffer.Unpooled.wrappedBuffer(HexFormat.of().parseHex(hex))).readNbt(NbtAccounter.unlimitedHeap());
  }

  // ---- load ----

  static void load(Path pack, Path out) throws Exception {
    var registries = access(List.of(pack)); var ops = registries.createSerializationContext(NbtOps.INSTANCE);
    var sent = new JsonObject(); var tags = new JsonObject();
    RegistrySynchronization.packRegistries(ops, registries, Set.of(net.minecraft.server.packs.repository.KnownPack.vanilla("core")), (key, entries) -> {
      var rows = new JsonArray();
      for (var entry : entries) { var row = new JsonArray(); row.add(entry.id().toString()); row.add(entry.data().<JsonElement>map(t -> new JsonPrimitive(hex(t))).orElse(JsonNull.INSTANCE)); rows.add(row); }
      sent.add(key.identifier().toString(), rows);
      tags.add(key.identifier().toString(), tags(registries.lookupOrThrow(key)));
    });
    var all = new JsonObject(); all.add("sent", sent); all.add("tags", tags); all.add("facts", facts(registries));
    Files.writeString(out, new GsonBuilder().serializeNulls().create().toJson(all));
    System.out.println("PASS: " + sent.size() + " registries");
  }
  static <T> JsonObject tags(Registry<T> registry) {
    var out = new JsonObject();
    registry.getTags().forEach(tag -> { var ids = new JsonArray(); tag.forEach(h -> ids.add(registry.getId(h.value()))); out.add(tag.key().location().toString(), ids); });
    return out;
  }

  /** The rows other oracles write of vanilla's elements, in the order of the registry. */
  static JsonObject facts(RegistryAccess access) throws Exception {
    var out = new JsonObject();
    var paintings = new JsonArray();
    access.lookupOrThrow(Registries.PAINTING_VARIANT).listElements().forEach(h -> {
      var o = new JsonObject(); o.addProperty("id", name(h)); o.addProperty("width", h.value().width()); o.addProperty("height", h.value().height());
      o.addProperty("placeable", h.is(net.minecraft.tags.PaintingVariantTags.PLACEABLE)); paintings.add(o);
    });
    out.add("paintings", paintings);
    var songs = new JsonArray();
    access.lookupOrThrow(Registries.JUKEBOX_SONG).listElements().forEach(h -> {
      var o = new JsonObject(); o.addProperty("name", name(h)); o.addProperty("length_ticks", h.value().lengthInTicks());
      o.addProperty("comparator_output", h.value().comparatorOutput()); songs.add(o);
    });
    out.add("songs", songs);
    var instruments = new JsonObject();
    access.lookupOrThrow(Registries.INSTRUMENT).listElements().forEach(h -> {
      var o = new JsonObject(); var v = h.value(); o.addProperty("sound", sound(v.soundEvent())); o.addProperty("range", v.range());
      o.addProperty("ticks", net.minecraft.util.Mth.floor(v.useDuration() * 20.0F)); o.addProperty("damage", v.durabilityDamage()); instruments.add(name(h), o);
    });
    out.add("instruments", instruments);
    var damage = new JsonObject();
    access.lookupOrThrow(Registries.DAMAGE_TYPE).listElements().forEach(h -> {
      var o = new JsonObject(); var v = h.value(); o.addProperty("message_id", v.msgId()); o.addProperty("scaling", v.scaling().getSerializedName());
      o.addProperty("sound", v.effects().sound().location().toString()); o.addProperty("exhaustion", v.exhaustion());
      o.addProperty("death_message_type", v.deathMessageType().getSerializedName()); damage.add(name(h), o);
    });
    out.add("damage_types", damage);
    var variants = new JsonObject();
    for (var key : AnimalOracle.VARIANTS) variants.add(key.identifier().toString(), variants(access, key));
    out.add("variants", variants);
    var voices = new JsonObject();
    for (var key : List.of(Registries.COW_SOUND_VARIANT, Registries.PIG_SOUND_VARIANT, Registries.CHICKEN_SOUND_VARIANT, Registries.CAT_SOUND_VARIANT, Registries.WOLF_SOUND_VARIANT))
      voices.add(key.identifier().toString(), voices(access, key));
    out.add("sound_variants", voices);
    var cubes = new JsonArray();
    access.lookupOrThrow(Registries.SULFUR_CUBE_ARCHETYPE).listElements().forEach(h -> {
      var a = h.value(); var o = new JsonObject(); o.addProperty("name", name(h)); o.add("items", set(a.items()));
      var modifiers = new JsonArray();
      for (var m : a.attributeModifiers()) {
        var row = new JsonObject(); row.addProperty("attribute", m.attribute().getRegisteredName()); row.addProperty("id", m.modifier().id().toString());
        row.addProperty("amount", m.modifier().amount()); row.addProperty("operation", m.modifier().operation().getSerializedName()); modifiers.add(row);
      }
      o.add("modifiers", modifiers); o.addProperty("buoyant", a.buoyant());
      o.addProperty("horizontal_power", a.knockbackModifiers().horizontalPower()); o.addProperty("vertical_power", a.knockbackModifiers().verticalPower());
      var s = a.soundSettings(); o.addProperty("hit_sound", sound(s.hitSound())); o.addProperty("push_sound", sound(s.pushSound()));
      o.addProperty("push_threshold", s.pushSoundImpulseThreshold()); o.addProperty("push_cooldown", s.pushSoundCooldown());
      o.add("explosion", a.explosion().<JsonElement>map(e -> { var row = new JsonObject(); row.addProperty("power", e.power()); row.addProperty("fire", e.causesFire()); row.addProperty("fuse", e.fuse()); return row; }).orElse(JsonNull.INSTANCE));
      o.add("contact", a.contactDamage().<JsonElement>map(c -> {
        var row = new JsonObject(); row.addProperty("type", c.damageType().getRegisteredName());
        row.add("amount", net.minecraft.util.valueproviders.FloatProviders.CODEC.encodeStart(JsonOps.INSTANCE, c.amount()).getOrThrow());
        row.addProperty("attributed", c.attributeToSource()); return row;
      }).orElse(JsonNull.INSTANCE));
      MobAiOracle.locationEffects(o, a, access);
      cubes.add(o);
    });
    out.add("archetypes", cubes);
    var enchantments = new JsonArray();
    access.lookupOrThrow(Registries.ENCHANTMENT).listElements().forEach(h -> enchantments.add(LootOracle.enchantment(h)));
    out.add("enchantments", enchantments);
    var biomes = new JsonObject();
    access.lookupOrThrow(Registries.BIOME).listElements().forEach(h -> {
      var o = new JsonObject(); var b = h.value(); var full = net.minecraft.world.level.biome.Biome.DIRECT_CODEC.encodeStart(access.createSerializationContext(JsonOps.INSTANCE), b).getOrThrow().getAsJsonObject();
      for (var key : List.of("has_precipitation", "temperature", "temperature_modifier", "downfall")) if (full.has(key)) o.add(key, full.get(key));
      var carvers = new JsonArray(); b.getGenerationSettings().getCarvers().forEach(c -> carvers.add(c.getRegisteredName())); o.add("carvers", carvers);
      var steps = new JsonArray(); o.add("features", steps);
      for (var step : b.getGenerationSettings().features()) { var names = new JsonArray(); step.forEach(f -> names.add(f.getRegisteredName())); steps.add(names); }
      biomes.add(name(h), o);
    });
    out.add("biomes", biomes);
    var json = access.createSerializationContext(JsonOps.INSTANCE);
    out.add("timelines", EnvironmentOracle.elements(access, json, Registries.TIMELINE, net.minecraft.world.timeline.Timeline.DIRECT_CODEC));
    out.add("dimension_types", EnvironmentOracle.elements(access, json, Registries.DIMENSION_TYPE, net.minecraft.world.level.dimension.DimensionType.DIRECT_CODEC));
    return out;
  }
  static String name(Holder.Reference<?> h) { return h.key().identifier().toString(); }
  static JsonElement set(HolderSet<?> set) {
    return set.unwrapKey().<JsonElement>map(tag -> new JsonPrimitive(tag.location().toString())).orElseGet(() -> { var names = new JsonArray(); set.forEach(h -> names.add(h.getRegisteredName())); return names; });
  }
  /** A sound by its name, one written in the element with its range. */
  static String sound(java.util.Optional<Holder<SoundEvent>> h) { return h.map(RegistryPack::sound).orElse(null); }
  static String sound(Holder<SoundEvent> h) {
    var s = h.value(); return s.location() + (h.unwrapKey().isEmpty() && s.fixedRange().isPresent() ? " " + s.fixedRange().get() : "");
  }
  @SuppressWarnings({"unchecked", "rawtypes"})
  static JsonArray variants(RegistryAccess access, ResourceKey key) {
    var out = new JsonArray();
    for (var entry : (List<Holder.Reference<?>>) access.lookupOrThrow(key).listElements().toList()) {
      var o = new JsonObject(); o.addProperty("name", name(entry)); var selectors = new JsonArray();
      for (var s : (List<PriorityProvider.Selector<?, ?>>) (List) ((PriorityProvider) entry.value()).selectors()) {
        var so = new JsonObject(); so.addProperty("priority", s.priority());
        if (s.condition().isEmpty()) so.add("biomes", JsonNull.INSTANCE);
        else if (s.condition().get() instanceof BiomeCheck check) so.add("biomes", set(check.requiredBiomes()));
        else if (s.condition().get() instanceof StructureCheck check) so.add("structures", set(check.requiredStructures()));
        else if (s.condition().get() instanceof MoonBrightnessCheck check) {
          var range = new JsonArray(); for (var end : List.of(check.range().min(), check.range().max())) range.add(end.<JsonElement>map(JsonPrimitive::new).orElse(JsonNull.INSTANCE));
          so.add("moon", range);
        } else throw new AssertionError(s);
        selectors.add(so);
      }
      o.add("selectors", selectors); out.add(o);
    }
    return out;
  }
  /** Every sound of a set under its record component's name. */
  static JsonObject voices(Object record) throws Exception {
    var out = new JsonObject();
    for (var part : record.getClass().getRecordComponents()) {
      var value = part.getAccessor().invoke(record);
      if (value instanceof Optional<?> given) { if (given.isEmpty()) continue; value = given.get(); }
      var name = part.getName().replaceAll("Sounds?$", "").replaceAll("([A-Z])", "_$1").toLowerCase(Locale.ROOT);
      if (value instanceof Holder<?> h) out.addProperty(name, sound((Holder<SoundEvent>) h)); else out.add(name, voices(value));
    }
    return out;
  }
  @SuppressWarnings({"unchecked", "rawtypes"})
  static JsonObject voices(RegistryAccess access, ResourceKey key) throws Exception {
    var out = new JsonObject();
    for (var entry : (List<Holder.Reference<?>>) access.lookupOrThrow(key).listElements().toList()) out.add(name(entry), voices(entry.value()));
    return out;
  }

  // ---- shared ----

  static RegistryAccess access(List<Path> packs) throws Exception { return WorldgenFactsOracle.loadRegistries(packs); }
  static String hex(Tag tag) {
    var buf = new net.minecraft.network.FriendlyByteBuf(io.netty.buffer.Unpooled.buffer()); buf.writeNbt(tag);
    var bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes); return HexFormat.of().formatHex(bytes);
  }
  static Codec<Object> codec(String registry) { return codec(RegistryDataLoader.WORLD_REGISTRIES, registry); }
  static Codec<Object> network(String registry) { return codec(RegistryDataLoader.SYNCHRONIZED_REGISTRIES, registry); }
  @SuppressWarnings("unchecked")
  static Codec<Object> codec(List<RegistryDataLoader.RegistryData<?>> all, String registry) {
    for (var data : all) if (data.key().identifier().getPath().equals(registry)) return (Codec<Object>) data.elementCodec();
    throw new AssertionError(registry);
  }

  public static void main(String[] a) throws Exception {
    switch (a[0]) {
      case "make" -> make(Path.of(a[1]), Long.parseLong(a[2]));
      case "cases" -> cases(Path.of(a[1]), Long.parseLong(a[2]), Integer.parseInt(a[3]));
      case "verify" -> verify(Path.of(a[1]), Path.of(a[2]));
      default -> load(Path.of(a[1]), Path.of(a[2]));
    }
    // The game's worker threads keep a program alive.
    System.exit(0);
  }
}
