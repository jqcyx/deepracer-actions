"""Reward for re:Invent 2018, adapted from henry2-9/AWS-DeepRacer v1.3."""


def reward_function(params):
    minimum_reward = 1e-3
    if params.get("is_offtrack", False) or not params["all_wheels_on_track"]:
        return minimum_reward

    distance_from_center = params["distance_from_center"]
    track_width = params["track_width"]
    speed = params["speed"]
    steering = abs(params["steering_angle"])

    if distance_from_center <= 0.10 * track_width:
        reward = 1.0
    elif distance_from_center <= 0.25 * track_width:
        reward = 0.5
    elif distance_from_center <= 0.50 * track_width:
        reward = 0.1
    else:
        return minimum_reward

    if steering < 5:
        reward *= 1.4
    elif steering >= 15:
        reward *= 0.8

    if speed >= 3.0 and steering < 10:
        reward *= 1.5
    elif speed <= 2.0 and steering > 15:
        reward *= 1.2
    else:
        reward *= 0.9

    return float(reward)
