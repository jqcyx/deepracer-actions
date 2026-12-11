def reward_function(params):
    """Reward staying close to the centerline and discourage sharp steering."""
    distance = params["distance_from_center"]
    width = params["track_width"]
    if not params["all_wheels_on_track"]:
        return 0.001

    if distance <= 0.1 * width:
        reward = 1.0
    elif distance <= 0.25 * width:
        reward = 0.5
    else:
        reward = 0.1

    if abs(params["steering_angle"]) > 15:
        reward *= 0.8
    return reward
