//! Teams as mobs read them (VMC-052b): which members are on which team, and
//! what a team's collision rule and friendly fire say. A group hands them to
//! its mobs' world when the scoreboard's teams change; with no team there is
//! nothing here, and every question costs one emptiness check.

use crate::physics::mob::{Collision, Side};
use std::collections::HashMap;

pub type Uuid = [u8; 16];

#[derive(Clone, Debug, PartialEq)]
pub struct Team {
    pub name: String,
    pub collision: Collision,
    pub friendly_fire: bool,
}

/// Every team, and the team of each member that is an entity.
#[derive(Clone, Debug, Default)]
pub struct Teams {
    teams: Vec<Team>,
    members: HashMap<Uuid, u16>,
}

impl Teams {
    /// `members` names its team by its place in `teams`; one past them is
    /// on none.
    pub fn new(teams: Vec<Team>, members: impl IntoIterator<Item = (Uuid, u16)>) -> Teams {
        let count = teams.len();
        let members = members
            .into_iter()
            .filter(|&(_, team)| (team as usize) < count)
            .collect();
        Teams { teams, members }
    }

    /// `Entity.getTeam`: its place among the teams.
    pub fn of(&self, uuid: &Uuid) -> Option<u16> {
        if self.members.is_empty() {
            return None;
        }
        self.members.get(uuid).copied()
    }

    /// `Entity.isAlliedTo` between members: both on the same team.
    pub fn allied(&self, a: &Uuid, b: &Uuid) -> bool {
        self.of(a).is_some_and(|team| self.of(b) == Some(team))
    }

    /// `Entity.doTeamsAllowDamage`: not between members of a team without
    /// friendly fire.
    pub fn allow_damage(&self, a: &Uuid, b: &Uuid) -> bool {
        match self.of(a) {
            Some(team) if self.of(b) == Some(team) => self.teams[team as usize].friendly_fire,
            _ => true,
        }
    }

    /// The team's name, for a mob that joins it.
    pub fn name(&self, uuid: &Uuid) -> Option<&str> {
        self.of(uuid).map(|t| self.teams[t as usize].name.as_str())
    }

    /// What pushes read of an entity's team.
    pub fn side(&self, uuid: &Uuid) -> Side {
        self.of(uuid).map_or(Side::default(), |team| Side {
            team: team + 1,
            collision: self.teams[team as usize].collision,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn team(name: &str, collision: Collision, friendly_fire: bool) -> Team {
        Team {
            name: name.into(),
            collision,
            friendly_fire,
        }
    }

    #[test]
    fn allies_and_damage_follow_the_team() {
        let teams = Teams::new(
            vec![
                team("red", Collision::Always, false),
                team("blue", Collision::Always, true),
            ],
            [
                ([1; 16], 0),
                ([2; 16], 0),
                ([3; 16], 1),
                ([4; 16], 1),
                ([5; 16], 9),
            ],
        );
        assert!(teams.allied(&[1; 16], &[2; 16]) && !teams.allow_damage(&[1; 16], &[2; 16]));
        assert!(teams.allied(&[3; 16], &[4; 16]) && teams.allow_damage(&[3; 16], &[4; 16]));
        assert!(!teams.allied(&[1; 16], &[3; 16]) && teams.allow_damage(&[1; 16], &[3; 16]));
        // Two entities without a team are no allies.
        assert!(!teams.allied(&[5; 16], &[6; 16]) && teams.allow_damage(&[5; 16], &[6; 16]));
    }

    /// `EntitySelector.pushableBy`, either way round.
    #[test]
    fn pushes_follow_both_collision_rules() {
        use Collision::*;
        let side = |team, collision| Side { team, collision };
        // The rule of a team, whether its members push one another, and
        // whether they and an entity without a team do.
        for (rule, own, others) in [
            (Always, true, true),
            (Never, false, false),
            (PushOtherTeams, true, false),
            (PushOwnTeam, false, true),
        ] {
            let member = side(1, rule);
            assert_eq!(member.pushes(member), own, "{rule:?}");
            assert_eq!(member.pushes(Side::default()), others, "{rule:?}");
            assert_eq!(Side::default().pushes(member), others, "{rule:?}");
            assert_eq!(member.pushes(side(2, Always)), others, "{rule:?}");
            assert!(!member.pushes(side(2, Never)), "{rule:?}");
            assert!(!side(2, PushOtherTeams).pushes(member), "{rule:?}");
        }
    }
}
